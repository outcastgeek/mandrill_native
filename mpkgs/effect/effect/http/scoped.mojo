"""Scoped HTTP acquisition and lexical response use through canonical resources."""
from ..core.defect import LibraryDefect
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Defect,
    LibraryDefect,
)
from effect.memory.storage import SharedSlot, PreparedMemory, MemoryError
from effect.memory.cleanup import (
    PreparedCleanupConfig,
    PreparedCleanupReservation,
)
from effect.runtime.poll import PendingOperation, RunContext
from effect.scope.owner import ResourceValue
from effect.scope.shared import SharedScope
from effect.scope.execution import PreparedScopedExecution
from effect.scope.resource import ResourceBinding
from effect.http.lifecycle import HttpBody, HttpResponseClose, append_retirement
from effect.http.response import HttpResponse, text
from effect.http.request import HttpRequest, HttpStatus
from effect.http.body import HttpBodyText
from effect.http.construction import (
    HttpResponseContext,
    FetchFailure,
    http_request,
)
from effect.http.transport import HasHttpTransport


@fieldwise_init
struct _CloseBuffer[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var reservation: Optional[PreparedCleanupReservation[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()


@fieldwise_init
struct _ResponseRelease[
    B: HttpBody, Native: Movable & Deinitable, Domain: Movable & Deinitable
](PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[Self.Domain]
    var closing: HttpResponseClose[Self.B, Self.Native]
    var reservation: Optional[PreparedCleanupReservation[Self.Domain]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()
        require_owned_capture[Self.B.Close]()
        require_owned_capture[Self.Native]()
        require_owned_capture[Self.Domain]()

    def request_interrupt(mut self):
        pass

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        guard case .some(var result) = self.closing.poll(context) else:
            return None
        return append_retirement[NoneType, Self.Domain](
            self.reservation.take(),
            Outcome[NoneType, Self.E].success(None),
            result^,
        )

    def settle_driver_loss(mut self) -> Self.E:
        var reason = self.closing.settle_driver_loss()
        if not self.reservation:
            return self.driver_lost()
        var result = append_retirement[NoneType, Self.Domain](
            self.reservation.take(),
            Outcome[NoneType, Self.E].success(None),
            Outcome[NoneType, FailureReason[Defect]].failure(reason^),
        )
        try:
            _ = result^.take()
        except failure:
            return failure^
        return self.driver_lost()


def _release[
    B: HttpBody, Native: Movable & Deinitable, E: Movable & Deinitable
](
    capture: SharedSlot[_CloseBuffer[E]],
    var response: HttpResponse[B, Native],
    primary: PrimaryOutcome[E],
) raises FailureReason[E] -> _ResponseRelease[B, Native, E]:
    var reservation: Optional[PreparedCleanupReservation[E]] = None
    var state = capture._unsafe_mut_pointer()
    with BlockingScopedLock(state[].gate):
        if state[].reservation:
            reservation = state[].reservation.take()
    if not reservation:
        raise FailureReason[E].defected(
            Defect.library(LibraryDefect.ResourceReleasedTwice)
        )
    return _ResponseRelease[B, Native, E](response^.close(), reservation^)


@fieldwise_init
struct _ReserveClose[E: Movable & Deinitable, R: HasMemory & HasHttpTransport](
    Movable, UnsafeAuditedCapture
):
    var cleanup: PreparedCleanupConfig[Self.E]
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()


def _reserve[
    E: Movable & Deinitable, R: HasMemory & HasHttpTransport
](capture: _ReserveClose[E, R], mut env: R) -> Outcome[
    PreparedCleanupReservation[E], E
]:
    try:
        return Outcome[PreparedCleanupReservation[E], E].success(
            capture.cleanup.reserve_failures(env.memory())
        )
    except error:
        return Outcome[PreparedCleanupReservation[E], E].failure(
            capture.construction.capacity_error(error)
        )


@fieldwise_init
struct _StatusCallbacks[
    E: Movable & Deinitable,
    Accept: def(HttpStatus) -> Bool,
    Mapper: def(var FetchFailure) -> E,
](Movable, UnsafeAuditedCapture):
    var accept: Self.Accept
    var mapper: Self.Mapper

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Accept]()
        require_owned_capture[Self.Mapper]()


@fieldwise_init
struct _FetchMapper[
    E: Movable & Deinitable, Mapper: def(var FetchFailure) -> E
](Movable, UnsafeAuditedCapture, def(var FetchFailure) -> E):
    var owner: SharedSlot[Self.Mapper]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Mapper]()

    def __call__(self, var failure: FetchFailure) -> Self.E:
        return self.owner.value()(failure^)


@fieldwise_init
struct _StatusMapper[
    E: Movable & Deinitable,
    Accept: def(HttpStatus) -> Bool,
    Mapper: def(var FetchFailure) -> E,
](Movable, UnsafeAuditedCapture, def(var FetchFailure) -> E):
    var owner: SharedSlot[_StatusCallbacks[Self.E, Self.Accept, Self.Mapper]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Accept]()
        require_owned_capture[Self.Mapper]()

    def __call__(self, var failure: FetchFailure) -> Self.E:
        return self.owner.value().mapper(failure^)


@fieldwise_init
struct _RequestPlan[
    B: HttpBody,
    E: Movable & Deinitable,
    R: HasMemory & HasHttpTransport,
    Accept: def(HttpStatus) -> Bool,
    Mapper: def(var FetchFailure) -> E,
](Movable, UnsafeAuditedCapture):
    var acquire: Effect[
        HttpResponse[Self.B, Self.R.Transport.Error], Self.E, Self.R
    ]
    var scope: SharedScope[Self.E]
    var callbacks: SharedSlot[
        _StatusCallbacks[Self.E, Self.Accept, Self.Mapper]
    ]
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.Accept]()
        require_owned_capture[Self.Mapper]()


def _status[
    B: HttpBody, E: Movable & Deinitable
](response: HttpResponse[B, E]) -> HttpStatus:
    return response.status


def _checked[
    B: HttpBody,
    E: Movable & Deinitable,
    R: HasMemory & HasHttpTransport,
    Accept: def(HttpStatus) -> Bool,
    Mapper: def(var FetchFailure) -> E,
](
    plan: SharedSlot[_RequestPlan[B, E, R, Accept, Mapper]],
    var response: ResourceValue[HttpResponse[B, R.Transport.Error]],
    mut env: R,
) -> Effect[ResourceValue[HttpResponse[B, R.Transport.Error]], E, R]:
    comptime Result = Effect[
        ResourceValue[HttpResponse[B, R.Transport.Error]], E, R
    ]
    var status = response.with_value(_status[B, R.Transport.Error])
    var outcome: Outcome[
        ResourceValue[HttpResponse[B, R.Transport.Error]], FailureReason[E]
    ]
    if status and plan.value().callbacks.value().accept(status.value()):
        outcome = Outcome[
            ResourceValue[HttpResponse[B, R.Transport.Error]], FailureReason[E]
        ].success(response^)
    elif status:
        outcome = Outcome[
            ResourceValue[HttpResponse[B, R.Transport.Error]], FailureReason[E]
        ].failure(
            FailureReason[E].expected(
                plan.value()
                .callbacks.value()
                .mapper(FetchFailure.http(status.value()))
            )
        )
    else:
        outcome = Outcome[
            ResourceValue[HttpResponse[B, R.Transport.Error]], FailureReason[E]
        ].failure(
            FailureReason[E].defected(
                Defect.library(LibraryDefect.ResourceReleasedTwice)
            )
        )
    return Result.from_exit_once_with_storage(
        plan.value().construction, outcome^
    )


def _acquire[
    B: HttpBody,
    E: Movable & Deinitable,
    R: HasMemory & HasHttpTransport & Deinitable,
    Accept: def(HttpStatus) -> Bool,
    Mapper: def(var FetchFailure) -> E,
](
    plan: SharedSlot[_RequestPlan[B, E, R, Accept, Mapper]],
    var reservation: PreparedCleanupReservation[E],
    mut env: R,
) -> Effect[ResourceValue[HttpResponse[B, R.Transport.Error]], E, R]:
    comptime Binding = ResourceBinding[
        SharedSlot[_CloseBuffer[E]],
        HttpResponse[B, R.Transport.Error],
        E,
        R,
        _ResponseRelease[B, R.Transport.Error, E],
        _release[B, R.Transport.Error, E],
    ]
    try:
        var memory = plan.value().construction.memory().try_clone()
        var close = (
            memory.reserve[_CloseBuffer[E]]()
            .initialize(_CloseBuffer[E](BlockingSpinLock(), reservation^))
            .share()
        )
        var binding = Binding.new(
            plan.value().acquire.try_clone_shared(), close^, memory
        )
        var acquired = binding.acquire_scoped_with_storage(
            plan.value().construction, plan.value().scope
        )
        return acquired^.flat_map_with_storage[
            SharedSlot[_RequestPlan[B, E, R, Accept, Mapper]],
            ResourceValue[HttpResponse[B, R.Transport.Error]],
            _checked[B, E, R, Accept, Mapper],
        ](plan.value().construction, plan.try_clone())
    except error:
        return Effect[
            ResourceValue[HttpResponse[B, R.Transport.Error]], E, R
        ].refused(error^, plan.value().construction._on_memory)


def request[
    E: Movable & Deinitable,
    R: HasMemory & HasHttpTransport & Deinitable,
    Accept: def(HttpStatus) -> Bool,
    Mapper: def(var FetchFailure) -> E,
](
    construction: EffectConstruction[E, R],
    response: HttpResponseContext[E],
    scope: SharedScope[E],
    var request_value: HttpRequest,
    var accept_status: Accept,
    var on_error: Mapper,
) -> Effect[
    ResourceValue[HttpResponse[R.Transport.Body, R.Transport.Error]], E, R
]:
    comptime B = R.Transport.Body
    comptime Plan = _RequestPlan[B, E, R, Accept, Mapper]
    comptime Result = Effect[
        ResourceValue[HttpResponse[B, R.Transport.Error]], E, R
    ]
    try:
        var callbacks = (
            construction.memory()
            .reserve[_StatusCallbacks[E, Accept, Mapper]]()
            .initialize(
                _StatusCallbacks[E, Accept, Mapper](accept_status^, on_error^)
            )
            .share()
        )
        var acquire = http_request[E, R, _StatusMapper[E, Accept, Mapper]](
            construction,
            response,
            request_value^,
            _StatusMapper[E, Accept, Mapper](callbacks.try_clone()),
        )
        var memory = construction.memory().try_clone()
        var shared = acquire._try_clone_preserving_refusal(memory)
        var plan = (
            memory.reserve[Plan]()
            .initialize(
                Plan(
                    shared^,
                    scope.try_clone(),
                    callbacks^,
                    construction.try_clone(),
                )
            )
            .share()
        )
        var close = Effect[
            PreparedCleanupReservation[E], E, R
        ]._leaf_with_storage[_ReserveClose[E, R], _reserve[E, R]](
            construction,
            _ReserveClose[E, R](
                response.cleanup.try_clone(), construction.try_clone()
            ),
        )
        return close^.flat_map_with_storage[
            SharedSlot[Plan],
            ResourceValue[HttpResponse[B, R.Transport.Error]],
            _acquire[B, E, R, Accept, Mapper],
        ](construction, plan^)
    except error:
        return Result.refused(error^, construction._on_memory)


@fieldwise_init
struct _UseCallbacks[
    A: Movable & Deinitable,
    B: HttpBody,
    E: Movable & Deinitable,
    R: HasMemory & HasHttpTransport,
    Accept: def(HttpStatus) -> Bool,
    Mapper: def(var FetchFailure) -> E,
    Use: def(var ResourceValue[HttpResponse[B, R.Transport.Error]]) -> Effect[
        A, E, R
    ],
](Movable, UnsafeAuditedCapture):
    var status: _StatusCallbacks[Self.E, Self.Accept, Self.Mapper]
    var use: Self.Use
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Accept]()
        require_owned_capture[Self.Mapper]()
        require_owned_capture[Self.Use]()


@fieldwise_init
struct _UseMapper[
    A: Movable & Deinitable,
    B: HttpBody,
    E: Movable & Deinitable,
    R: HasMemory & HasHttpTransport,
    Accept: def(HttpStatus) -> Bool,
    Mapper: def(var FetchFailure) -> E,
    Use: def(var ResourceValue[HttpResponse[B, R.Transport.Error]]) -> Effect[
        A, E, R
    ],
](Movable, UnsafeAuditedCapture, def(var FetchFailure) -> E):
    var owner: SharedSlot[
        _UseCallbacks[
            Self.A, Self.B, Self.E, Self.R, Self.Accept, Self.Mapper, Self.Use
        ]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Accept]()
        require_owned_capture[Self.Mapper]()
        require_owned_capture[Self.Use]()

    def __call__(self, var failure: FetchFailure) -> Self.E:
        return self.owner.value().status.mapper(failure^)


@fieldwise_init
struct _UsePlan[
    A: Movable & Deinitable,
    B: HttpBody,
    E: Movable & Deinitable,
    R: HasMemory & HasHttpTransport,
    Accept: def(HttpStatus) -> Bool,
    Mapper: def(var FetchFailure) -> E,
    Use: def(var ResourceValue[HttpResponse[B, R.Transport.Error]]) -> Effect[
        A, E, R
    ],
](Movable, UnsafeAuditedCapture):
    var acquire: Effect[
        HttpResponse[Self.B, Self.R.Transport.Error], Self.E, Self.R
    ]
    var callbacks: SharedSlot[
        _UseCallbacks[
            Self.A, Self.B, Self.E, Self.R, Self.Accept, Self.Mapper, Self.Use
        ]
    ]
    var construction: EffectConstruction[Self.E, Self.R]
    var execution: PreparedScopedExecution[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.Accept]()
        require_owned_capture[Self.Mapper]()
        require_owned_capture[Self.Use]()


def _use[
    A: Movable & Deinitable,
    B: HttpBody,
    E: Movable & Deinitable,
    R: HasMemory & HasHttpTransport,
    Accept: def(HttpStatus) -> Bool,
    Mapper: def(var FetchFailure) -> E,
    Use: def(var ResourceValue[HttpResponse[B, R.Transport.Error]]) -> Effect[
        A, E, R
    ],
](
    capture: SharedSlot[_UseCallbacks[A, B, E, R, Accept, Mapper, Use]],
    var response: ResourceValue[HttpResponse[B, R.Transport.Error]],
    mut env: R,
) -> Effect[A, E, R]:
    comptime Result = Effect[A, E, R]
    var status = response.with_value(_status[B, R.Transport.Error])
    if status and capture.value().status.accept(status.value()):
        return capture.value().use(response^)
    var reason: FailureReason[E]
    if status:
        reason = FailureReason[E].expected(
            capture.value().status.mapper(FetchFailure.http(status.value()))
        )
    else:
        reason = FailureReason[E].defected(
            Defect.library(LibraryDefect.ResourceReleasedTwice)
        )
    return Result.from_exit_once_with_storage(
        capture.value().construction,
        Outcome[A, FailureReason[E]].failure(reason^),
    )


def _bind_use[
    A: Movable & Deinitable,
    B: HttpBody,
    E: Movable & Deinitable,
    R: HasMemory & HasHttpTransport & Deinitable,
    Accept: def(HttpStatus) -> Bool,
    Mapper: def(var FetchFailure) -> E,
    Use: def(var ResourceValue[HttpResponse[B, R.Transport.Error]]) -> Effect[
        A, E, R
    ],
](
    plan: SharedSlot[_UsePlan[A, B, E, R, Accept, Mapper, Use]],
    var reservation: PreparedCleanupReservation[E],
    mut env: R,
) -> Effect[A, E, R]:
    comptime Binding = ResourceBinding[
        SharedSlot[_CloseBuffer[E]],
        HttpResponse[B, R.Transport.Error],
        E,
        R,
        _ResponseRelease[B, R.Transport.Error, E],
        _release[B, R.Transport.Error, E],
    ]
    comptime Callbacks = SharedSlot[
        _UseCallbacks[A, B, E, R, Accept, Mapper, Use]
    ]
    try:
        var memory = plan.value().construction.memory().try_clone()
        var close = (
            memory.reserve[_CloseBuffer[E]]()
            .initialize(_CloseBuffer[E](BlockingSpinLock(), reservation^))
            .share()
        )
        var binding = Binding.new(
            plan.value().acquire.try_clone_shared(), close^, memory
        )
        return binding.use_with_storage[
            Callbacks, A, _use[A, B, E, R, Accept, Mapper, Use]
        ](
            plan.value().construction,
            plan.value().callbacks.try_clone(),
            plan.value().execution,
        )
    except error:
        return Effect[A, E, R].refused(
            error^, plan.value().construction._on_memory
        )


def with_response[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasHttpTransport & Deinitable,
    Accept: def(HttpStatus) -> Bool,
    Mapper: def(var FetchFailure) -> E,
    Use: def(
        var ResourceValue[HttpResponse[R.Transport.Body, R.Transport.Error]]
    ) -> Effect[A, E, R],
](
    construction: EffectConstruction[E, R],
    response: HttpResponseContext[E],
    execution: PreparedScopedExecution[E],
    var request_value: HttpRequest,
    var accept_status: Accept,
    var on_error: Mapper,
    var use_response: Use,
) -> Effect[A, E, R]:
    comptime B = R.Transport.Body
    comptime Callbacks = _UseCallbacks[A, B, E, R, Accept, Mapper, Use]
    comptime Plan = _UsePlan[A, B, E, R, Accept, Mapper, Use]
    try:
        var callbacks = (
            construction.memory()
            .reserve[Callbacks]()
            .initialize(
                Callbacks(
                    _StatusCallbacks[E, Accept, Mapper](
                        accept_status^, on_error^
                    ),
                    use_response^,
                    construction.try_clone(),
                )
            )
            .share()
        )
        var acquire = http_request[
            E, R, _UseMapper[A, B, E, R, Accept, Mapper, Use]
        ](
            construction,
            response,
            request_value^,
            _UseMapper[A, B, E, R, Accept, Mapper, Use](callbacks.try_clone()),
        )
        var memory = construction.memory().try_clone()
        var shared = acquire._try_clone_preserving_refusal(memory)
        var plan = (
            memory.reserve[Plan]()
            .initialize(
                Plan(
                    shared^,
                    callbacks^,
                    construction.try_clone(),
                    execution.try_clone(),
                )
            )
            .share()
        )
        var close = Effect[
            PreparedCleanupReservation[E], E, R
        ]._leaf_with_storage[_ReserveClose[E, R], _reserve[E, R]](
            construction,
            _ReserveClose[E, R](
                response.cleanup.try_clone(), construction.try_clone()
            ),
        )
        return close^.flat_map_with_storage[
            SharedSlot[Plan], A, _bind_use[A, B, E, R, Accept, Mapper, Use]
        ](construction, plan^)
    except error:
        return Effect[A, E, R].refused(error^, construction._on_memory)


def fetch_text[
    E: Movable & Deinitable,
    R: HasMemory & HasHttpTransport & Deinitable,
    Accept: def(HttpStatus) -> Bool,
    Mapper: def(var FetchFailure) -> E,
](
    construction: EffectConstruction[E, R],
    response: HttpResponseContext[E],
    execution: PreparedScopedExecution[E],
    var request_value: HttpRequest,
    var accept_status: Accept,
    var on_error: Mapper,
) -> Effect[HttpBodyText, E, R]:
    try:
        var mapper = (
            construction.memory()
            .reserve[Mapper]()
            .initialize(on_error^)
            .share()
        )
        var body_mapper = mapper.try_clone()
        var body_construction = construction.try_clone()

        def read(
            var resource: ResourceValue[
                HttpResponse[R.Transport.Body, R.Transport.Error]
            ]
        ) {var body_mapper^, var body_construction^} -> Effect[
            HttpBodyText, E, R
        ]:
            try:
                return text[R.Transport.Body, E, R, _FetchMapper[E, Mapper]](
                    body_construction,
                    resource,
                    _FetchMapper[E, Mapper](body_mapper.try_clone()),
                )
            except error:
                return Effect[HttpBodyText, E, R].refused(
                    error^, body_construction._on_memory
                )

        return with_response[
            HttpBodyText, E, R, Accept, _FetchMapper[E, Mapper], type_of(read)
        ](
            construction,
            response,
            execution,
            request_value^,
            accept_status^,
            _FetchMapper[E, Mapper](mapper^),
            read^,
        )
    except error:
        return Effect[HttpBodyText, E, R].refused(
            error^, construction._on_memory
        )
