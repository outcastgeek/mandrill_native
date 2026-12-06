"""Journalled terminal MAX races and recorded-winner activity replay.

The internal replay probe returns None only when no race has been recorded.
Public first uses the canonical scoped terminal-race runtime for that case.
"""
from std.utils import Variant
from std.builtin.rebind import rebind_var
from ..core.computation import Effect, EffectConstruction
from ..core.outcome import Outcome
from ..core.identity import _ErasedIdentity
from ..memory.storage import HasMemory, MemoryError
from .types import HasWorkflowEngine
from .identity import WorkflowRunId, WorkflowRaceId, WorkflowActivityId
from .typed_activity import ActivityRunError, ActivityAttempt
from .durable_branch import DurableBranch


@fieldwise_init
struct _Branch[X: Movable & Deinitable, B: Movable & Deinitable](Movable):
    var activity: Outcome[WorkflowActivityId, MemoryError]
    var source: ActivityRunError[Self.X, Self.B]


@fieldwise_init
struct _Engine[X: Movable & Deinitable](Movable):
    var source: Self.X


@fieldwise_init
struct _Uncertain[X: Movable & Deinitable](Movable):
    var race: WorkflowRaceId
    var source: Self.X


@fieldwise_init
struct _Mismatch(Movable):
    pass


@fieldwise_init
struct _Unknown(Movable):
    pass


@fieldwise_init
struct _Attempt(Movable):
    pass


@fieldwise_init
struct _Consumed(Movable):
    pass


struct DurableRaceError[X: Movable & Deinitable, B: Movable & Deinitable](
    Movable
):
    comptime Arms = Variant[
        _Branch[Self.X, Self.B],
        _Engine[Self.X],
        _Uncertain[Self.X],
        _Mismatch,
        _Unknown,
        _Attempt,
        _Consumed,
    ]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    def branch(
        var activity: WorkflowActivityId,
        var source: ActivityRunError[Self.X, Self.B],
    ) -> Self:
        return Self(
            Self.Arms(
                _Branch[Self.X, Self.B](
                    Outcome[WorkflowActivityId, MemoryError].success(activity^),
                    source^,
                )
            )
        )

    @staticmethod
    def engine(var source: Self.X) -> Self:
        return Self(Self.Arms(_Engine[Self.X](source^)))

    @staticmethod
    def uncertain_winner(var race: WorkflowRaceId, var source: Self.X) -> Self:
        return Self(Self.Arms(_Uncertain[Self.X](race^, source^)))

    @staticmethod
    def recorded_winner_mismatch() -> Self:
        return Self(Self.Arms(_Mismatch()))

    @staticmethod
    def recorded_winner_unknown() -> Self:
        return Self(Self.Arms(_Unknown()))

    @staticmethod
    def recorded_attempt_mismatch() -> Self:
        return Self(Self.Arms(_Attempt()))

    @staticmethod
    def input_consumed() -> Self:
        return Self(Self.Arms(_Consumed()))

    def kind(self) -> Int:
        if self._arm.isa[_Branch[Self.X, Self.B]]():
            return 0
        if self._arm.isa[_Engine[Self.X]]():
            return 1
        if self._arm.isa[_Uncertain[Self.X]]():
            return 2
        if self._arm.isa[_Mismatch]():
            return 3
        if self._arm.isa[_Unknown]():
            return 4
        if self._arm.isa[_Attempt]():
            return 5
        return 6

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^


@fieldwise_init
struct _Replay[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    L: def() -> Effect[Outcome[A, E], B, R],
    F: def() -> Effect[Outcome[A, E], B, R],
](Movable):
    var run: WorkflowRunId
    var race: WorkflowRaceId
    var attempt: ActivityAttempt
    var left: DurableBranch[Self.A, Self.E, Self.B, Self.R, Self.L]
    var right: DurableBranch[Self.A, Self.E, Self.B, Self.R, Self.F]
    var activity: EffectConstruction[
        ActivityRunError[Self.R.Engine.Error, Self.B], Self.R
    ]
    var target: EffectConstruction[
        DurableRaceError[Self.R.Engine.Error, Self.B], Self.R
    ]


def _branch_error[
    X: Movable & Deinitable, B: Movable & Deinitable
](
    identity: WorkflowActivityId, var source: ActivityRunError[X, B]
) -> DurableRaceError[X, B]:
    try:
        return .branch(identity.try_clone(), source^)
    except error:
        return DurableRaceError[X, B](
            DurableRaceError[X, B].Arms(
                _Branch[X, B](
                    Outcome[WorkflowActivityId, MemoryError].failure(error^),
                    source^,
                )
            )
        )


def _optional[
    A: Movable & Deinitable, E: Movable & Deinitable
](unused: NoneType, var value: Outcome[A, E]) -> Optional[Outcome[A, E]]:
    return value^


def _replay[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    L: def() -> Effect[Outcome[A, E], B, R],
    F: def() -> Effect[Outcome[A, E], B, R],
    on_memory: def(MemoryError) thin -> DurableRaceError[R.Engine.Error, B],
](request: _Replay[A, E, B, R, L, F], mut env: R) -> Effect[
    Optional[Outcome[A, E]], DurableRaceError[R.Engine.Error, B], R
]:
    comptime ErrorType = DurableRaceError[R.Engine.Error, B]
    comptime Program = Effect[Optional[Outcome[A, E]], ErrorType, R]
    comptime assert (
        R.Engine.Key == _ErasedIdentity
    ), "race requires checked typed workflow identities"
    var run: R.Engine.Key
    var race: R.Engine.Key
    try:
        run = rebind_var[R.Engine.Key](
            _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](
                request.run.try_clone()
            )
        )
        race = rebind_var[R.Engine.Key](
            _ErasedIdentity.from_stable[WorkflowRaceId.RoleType, 7](
                request.race.try_clone()
            )
        )
    except error:
        return .construction_refused(request.target, error^)
    from .types import StoredRecordedRace as RecordedRace

    var recorded: Optional[RecordedRace[R.Engine.Key]]
    try:
        recorded = env.workflow_engine().inspect_race_now(run, race)
    except error:
        return Program.from_result_once_with_storage(
            request.target,
            Outcome[Optional[Outcome[A, E]], ErrorType].failure(
                ErrorType.engine(error^)
            ),
        )
    try:
        if not recorded:
            return Program.from_result_once_with_storage(
                request.target,
                Outcome[Optional[Outcome[A, E]], ErrorType].success(None),
            )
        if recorded.value().attempt != Int(request.attempt.value()):
            return Program.from_result_once_with_storage(
                request.target,
                Outcome[Optional[Outcome[A, E]], ErrorType].failure(
                    ErrorType.recorded_attempt_mismatch()
                ),
            )
        var left_id = rebind_var[R.Engine.Key](
            _ErasedIdentity.from_stable[WorkflowActivityId.RoleType, 3](
                request.left.id().try_clone()
            )
        )
        var right_id = rebind_var[R.Engine.Key](
            _ErasedIdentity.from_stable[WorkflowActivityId.RoleType, 3](
                request.right.id().try_clone()
            )
        )
        if recorded.value().winner.equals(left_id):
            var selected = request.left._into_effect(
                request.run.try_clone(), request.attempt, request.activity
            )
            return (
                selected
                ^.map_error_with_storage[
                    WorkflowActivityId,
                    ErrorType,
                    _branch_error[R.Engine.Error, B],
                ](request.target, request.left.id().try_clone())
                ^.map_with_storage[
                    NoneType, Optional[Outcome[A, E]], _optional[A, E]
                ](request.target, None)
            )
        if recorded.value().winner.equals(right_id):
            var selected = request.right._into_effect(
                request.run.try_clone(), request.attempt, request.activity
            )
            return (
                selected
                ^.map_error_with_storage[
                    WorkflowActivityId,
                    ErrorType,
                    _branch_error[R.Engine.Error, B],
                ](request.target, request.right.id().try_clone())
                ^.map_with_storage[
                    NoneType, Optional[Outcome[A, E]], _optional[A, E]
                ](request.target, None)
            )
        return Program.from_result_once_with_storage(
            request.target,
            Outcome[Optional[Outcome[A, E]], ErrorType].failure(
                ErrorType.recorded_winner_unknown()
            ),
        )
    except error:
        return .construction_refused(request.target, error^)


def _replay_recorded[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    L: def() -> Effect[Outcome[A, E], B, R],
    F: def() -> Effect[Outcome[A, E], B, R],
    on_memory: def(MemoryError) thin -> DurableRaceError[R.Engine.Error, B],
](
    var run: WorkflowRunId,
    var race: WorkflowRaceId,
    attempt: ActivityAttempt,
    var left: DurableBranch[A, E, B, R, L],
    var right: DurableBranch[A, E, B, R, F],
    activity: EffectConstruction[ActivityRunError[R.Engine.Error, B], R],
    target: EffectConstruction[DurableRaceError[R.Engine.Error, B], R],
) -> Effect[Optional[Outcome[A, E]], DurableRaceError[R.Engine.Error, B], R]:
    try:
        var controls = target.memory().try_clone()
        var request = _Replay[A, E, B, R, L, F](
            run^,
            race^,
            attempt,
            left^,
            right^,
            activity.try_clone(),
            target.try_clone(),
        )
        return Effect[
            Optional[Outcome[A, E]], DurableRaceError[R.Engine.Error, B], R
        ].defer[
            _Replay[A, E, B, R, L, F],
            _replay[A, E, B, R, L, F, on_memory],
            on_memory,
        ](
            request^, controls
        )
    except error:
        return .construction_refused(target, error^)


from ..runtime.shared_fork import HasTaskSpawner
from ..runtime.effect_race import race_effects_with_storage
from ..scope.shared import SharedScope
from ..scope.execution import PreparedScopedExecution
from ..scope.scoped import scoped_with_storage
from ..core.outcome import FailureReason
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from .types import StoredRecordedRace as RecordedRace


@fieldwise_init
struct _Mapped[
    X: Movable & Deinitable,
    B: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var activity: WorkflowActivityId
    var construction: EffectConstruction[Self.T, Self.R]
    var map: def(var DurableRaceError[Self.X, Self.B]) thin -> Self.T

    @staticmethod
    def audit_capture():
        require_owned_capture[WorkflowActivityId]()
        require_owned_capture[EffectConstruction[Self.T, Self.R]]()
        # map is a thin function address; no application borrow is retained.


def _mapped_branch[
    X: Movable & Deinitable,
    B: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasMemory,
](capture: _Mapped[X, B, T, R], var source: ActivityRunError[X, B]) -> T:
    return capture.map(_branch_error[X, B](capture.activity, source^))


def _tag[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasMemory,
](
    capture: Tuple[WorkflowActivityId, EffectConstruction[T, R]],
    var value: Outcome[A, E],
    mut env: R,
) -> Effect[Tuple[WorkflowActivityId, Outcome[A, E]], T, R]:
    try:
        var identity = capture[0].try_clone()
        return .from_result_once_with_storage(
            capture[1], .success((identity^, value^))
        )
    except error:
        return .construction_refused(capture[1], error^)


@fieldwise_init
struct _Record[
    T: Movable & Deinitable,
    R: HasWorkflowEngine & HasMemory,
    B: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var run: WorkflowRunId
    var race: WorkflowRaceId
    var attempt: ActivityAttempt
    var construction: EffectConstruction[Self.T, Self.R]
    var map: def(
        var DurableRaceError[Self.R.Engine.Error, Self.B]
    ) thin -> Self.T

    @staticmethod
    def audit_capture():
        require_owned_capture[WorkflowRunId]()
        require_owned_capture[WorkflowRaceId]()
        require_owned_capture[EffectConstruction[Self.T, Self.R]]()
        # attempt is checked scalar; map is a thin function address.


def _record_winner[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
](
    capture: _Record[T, R, B],
    var selected: Tuple[WorkflowActivityId, Outcome[A, E]],
    mut env: R,
) -> Effect[Outcome[A, E], T, R]:
    comptime assert (
        R.Engine.Key == _ErasedIdentity
    ), "race requires checked typed identities"
    var winner, result = selected^
    var run: R.Engine.Key
    var expected: RecordedRace[R.Engine.Key]
    var uncertain: WorkflowRaceId
    try:
        run = rebind_var[R.Engine.Key](
            _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](
                capture.run.try_clone()
            )
        )
        var race = rebind_var[R.Engine.Key](
            _ErasedIdentity.from_stable[WorkflowRaceId.RoleType, 7](
                capture.race.try_clone()
            )
        )
        var raw_winner = rebind_var[R.Engine.Key](
            _ErasedIdentity.from_stable[WorkflowActivityId.RoleType, 3](winner^)
        )
        expected = RecordedRace[R.Engine.Key](
            race^, raw_winner^, Int(capture.attempt.value())
        )
        uncertain = capture.race.try_clone()
    except error:
        return .construction_refused(capture.construction, error^)
    # Admit the result recipe before the journal acknowledgement. No physical
    # allocation or application callback follows a successful acknowledgement.
    var output = Effect[Outcome[A, E], T, R].from_result_once_with_storage(
        capture.construction, .success(result^)
    )
    if output._refusal:
        return output^
    try:
        var stored = env.workflow_engine().record_race_now(run, expected)
        if (
            not stored.identity.equals(expected.identity)
            or not stored.winner.equals(expected.winner)
            or stored.attempt != expected.attempt
        ):
            return .from_result_once_with_storage(
                capture.construction,
                .failure(
                    capture.map(
                        DurableRaceError[
                            R.Engine.Error, B
                        ].recorded_winner_mismatch()
                    )
                ),
            )
        return output^
    except error:
        return .from_result_once_with_storage(
            capture.construction,
            .failure(
                capture.map(
                    DurableRaceError[R.Engine.Error, B].uncertain_winner(
                        uncertain^, error^
                    )
                )
            ),
        )


@fieldwise_init
struct _First[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    L: def() -> Effect[Outcome[A, E], B, R],
    F: def() -> Effect[Outcome[A, E], B, R],
    T: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var run: WorkflowRunId
    var race: WorkflowRaceId
    var attempt: ActivityAttempt
    var left: DurableBranch[Self.A, Self.E, Self.B, Self.R, Self.L]
    var right: DurableBranch[Self.A, Self.E, Self.B, Self.R, Self.F]
    var construction: EffectConstruction[Self.T, Self.R]
    var map: def(
        var DurableRaceError[Self.R.Engine.Error, Self.B]
    ) thin -> Self.T

    @staticmethod
    def audit_capture():
        require_owned_capture[WorkflowRunId]()
        require_owned_capture[WorkflowRaceId]()
        require_owned_capture[
            DurableBranch[Self.A, Self.E, Self.B, Self.R, Self.L]
        ]()
        require_owned_capture[
            DurableBranch[Self.A, Self.E, Self.B, Self.R, Self.F]
        ]()
        require_owned_capture[EffectConstruction[Self.T, Self.R]]()
        # attempt is checked scalar; map is thin, R is only a static type role.


def _first[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    L: def() -> Effect[Outcome[A, E], B, R],
    F: def() -> Effect[Outcome[A, E], B, R],
    T: Movable & Deinitable,
](
    capture: _First[A, E, B, R, L, F, T], scope: SharedScope[T], mut env: R
) raises FailureReason[T] -> Effect[Outcome[A, E], T, R]:
    comptime RaceError = DurableRaceError[R.Engine.Error, B]
    comptime Program = Effect[Outcome[A, E], T, R]
    comptime assert (
        R.Engine.Key == _ErasedIdentity
    ), "race requires checked typed identities"
    var run: R.Engine.Key
    var race: R.Engine.Key
    try:
        run = rebind_var[R.Engine.Key](
            _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](
                capture.run.try_clone()
            )
        )
        race = rebind_var[R.Engine.Key](
            _ErasedIdentity.from_stable[WorkflowRaceId.RoleType, 7](
                capture.race.try_clone()
            )
        )
    except error:
        return .construction_refused(capture.construction, error^)
    var recorded: Optional[RecordedRace[R.Engine.Key]]
    try:
        recorded = env.workflow_engine().inspect_race_now(run, race)
    except error:
        return .from_result_once_with_storage(
            capture.construction,
            .failure(capture.map(RaceError.engine(error^))),
        )
    try:
        if recorded and recorded.value().attempt != Int(
            capture.attempt.value()
        ):
            return .from_result_once_with_storage(
                capture.construction,
                .failure(capture.map(RaceError.recorded_attempt_mismatch())),
            )
        var left_id = capture.left.id().try_clone()
        var right_id = capture.right.id().try_clone()
        var activity = EffectConstruction[
            ActivityRunError[R.Engine.Error, B], R
        ](
            capture.construction.memory().try_clone(),
            ActivityRunError[R.Engine.Error, B].memory,
        )
        if recorded:
            var raw_left = rebind_var[R.Engine.Key](
                _ErasedIdentity.from_stable[WorkflowActivityId.RoleType, 3](
                    left_id.try_clone()
                )
            )
            var raw_right = rebind_var[R.Engine.Key](
                _ErasedIdentity.from_stable[WorkflowActivityId.RoleType, 3](
                    right_id.try_clone()
                )
            )
            if recorded.value().winner.equals(raw_left):
                var selected = capture.left._into_effect(
                    capture.run.try_clone(), capture.attempt, activity
                )
                return selected^.map_error_with_storage[
                    _Mapped[R.Engine.Error, B, T, R],
                    T,
                    _mapped_branch[R.Engine.Error, B, T, R],
                ](
                    capture.construction,
                    _Mapped[R.Engine.Error, B, T, R](
                        left_id^, capture.construction.try_clone(), capture.map
                    ),
                )
            if recorded.value().winner.equals(raw_right):
                var selected = capture.right._into_effect(
                    capture.run.try_clone(), capture.attempt, activity
                )
                return selected^.map_error_with_storage[
                    _Mapped[R.Engine.Error, B, T, R],
                    T,
                    _mapped_branch[R.Engine.Error, B, T, R],
                ](
                    capture.construction,
                    _Mapped[R.Engine.Error, B, T, R](
                        right_id^, capture.construction.try_clone(), capture.map
                    ),
                )
            return .from_result_once_with_storage(
                capture.construction,
                .failure(capture.map(RaceError.recorded_winner_unknown())),
            )
        var left = capture.left._into_effect(
            capture.run.try_clone(), capture.attempt, activity
        )
        var right = capture.right._into_effect(
            capture.run.try_clone(), capture.attempt, activity
        )
        var mapped_left = left^.map_error_with_storage[
            _Mapped[R.Engine.Error, B, T, R],
            T,
            _mapped_branch[R.Engine.Error, B, T, R],
        ](
            capture.construction,
            _Mapped[R.Engine.Error, B, T, R](
                left_id.try_clone(),
                capture.construction.try_clone(),
                capture.map,
            ),
        )
        var mapped_right = right^.map_error_with_storage[
            _Mapped[R.Engine.Error, B, T, R],
            T,
            _mapped_branch[R.Engine.Error, B, T, R],
        ](
            capture.construction,
            _Mapped[R.Engine.Error, B, T, R](
                right_id.try_clone(),
                capture.construction.try_clone(),
                capture.map,
            ),
        )
        var tagged_left = mapped_left^.flat_map_with_storage[
            Tuple[WorkflowActivityId, EffectConstruction[T, R]],
            Tuple[WorkflowActivityId, Outcome[A, E]],
            _tag[A, E, T, R],
        ](capture.construction, (left_id^, capture.construction.try_clone()))
        var tagged_right = mapped_right^.flat_map_with_storage[
            Tuple[WorkflowActivityId, EffectConstruction[T, R]],
            Tuple[WorkflowActivityId, Outcome[A, E]],
            _tag[A, E, T, R],
        ](capture.construction, (right_id^, capture.construction.try_clone()))
        var raced = race_effects_with_storage[
            Tuple[WorkflowActivityId, Outcome[A, E]], T, R
        ](capture.construction, scope, tagged_left^, tagged_right^)
        var commit = _Record[T, R, B](
            capture.run.try_clone(),
            capture.race.try_clone(),
            capture.attempt,
            capture.construction.try_clone(),
            capture.map,
        )
        return raced^.flat_map_with_storage[
            _Record[T, R, B], Outcome[A, E], _record_winner[A, E, B, T, R]
        ](capture.construction, commit^)
    except error:
        return .construction_refused(capture.construction, error^)


struct DurableRace:
    @staticmethod
    def first_mapped[
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        B: Movable & Deinitable,
        R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
        L: def() -> Effect[Outcome[A, E], B, R],
        F: def() -> Effect[Outcome[A, E], B, R],
        T: Movable & Deinitable,
        map_race: def(var DurableRaceError[R.Engine.Error, B]) thin -> T,
    ](
        construction: EffectConstruction[T, R],
        execution: PreparedScopedExecution[T],
        var run: WorkflowRunId,
        var race: WorkflowRaceId,
        attempt: ActivityAttempt,
        var left: DurableBranch[A, E, B, R, L],
        var right: DurableBranch[A, E, B, R, F],
    ) -> Effect[Outcome[A, E], T, R]:
        try:
            var capture = _First[A, E, B, R, L, F, T](
                run^,
                race^,
                attempt,
                left^,
                right^,
                construction.try_clone(),
                map_race,
            )
            return scoped_with_storage[
                _First[A, E, B, R, L, F, T],
                Outcome[A, E],
                T,
                R,
                _first[A, E, B, R, L, F, T],
            ](construction, capture^, 0, execution.try_clone())
        except error:
            return .construction_refused(construction, error^)

    @staticmethod
    def first[
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        B: Movable & Deinitable,
        R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
        L: def() -> Effect[Outcome[A, E], B, R],
        F: def() -> Effect[Outcome[A, E], B, R],
    ](
        construction: EffectConstruction[
            DurableRaceError[R.Engine.Error, B], R
        ],
        execution: PreparedScopedExecution[DurableRaceError[R.Engine.Error, B]],
        var run: WorkflowRunId,
        var race: WorkflowRaceId,
        attempt: ActivityAttempt,
        var left: DurableBranch[A, E, B, R, L],
        var right: DurableBranch[A, E, B, R, F],
    ) -> Effect[Outcome[A, E], DurableRaceError[R.Engine.Error, B], R]:
        return DurableRace.first_mapped[
            A,
            E,
            B,
            R,
            L,
            F,
            DurableRaceError[R.Engine.Error, B],
            _identity[R.Engine.Error, B],
        ](construction, execution, run^, race^, attempt, left^, right^)


def _identity[
    X: Movable & Deinitable, B: Movable & Deinitable
](var error: DurableRaceError[X, B]) -> DurableRaceError[X, B]:
    return error^
