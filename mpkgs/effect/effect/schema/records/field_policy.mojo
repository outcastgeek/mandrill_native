"""Required, optional and independently validated effectful record defaults."""
from .effect_state import FieldRef, ErrorPolicy
from ..prepared_codec import PreparedCodec
from ..context import ParseContext
from ..issue import SchemaIssue, SchemaIssueKind
from ..json import JsonValue
from ...core.computation import Effect, EffectConstruction, HasMemory, Exit
from ...core.outcome import Outcome, FailureReason
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import MemoryError, SharedSlot
from ...memory.admission import BoundedExit, BoundedFailureReason


trait FieldPolicy(Deinitable, Movable):
    comptime A: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime Env: HasMemory
    comptime required: Bool
    comptime conditional: Bool

    def annotation(self) raises MemoryError -> Optional[JsonValue]:
        return None

    def omit(self, value: Self.A) -> Bool:
        ...

    def missing[
        C: PreparedCodec, P: ErrorPolicy
    ](
        self,
        owner: FieldRef[Self],
        codec: C,
        var context: Optional[ParseContext],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.Error, Self.Env],
    ) -> Effect[Self.A, Self.Error, Self.Env]:
        ...


@fieldwise_init
struct Required[V: Movable & Deinitable, X: Movable & Deinitable, D: HasMemory](
    FieldPolicy
):
    comptime A = Self.V
    comptime Error = Self.X
    comptime Env = Self.D
    comptime required = True
    comptime conditional = False

    def omit(self, value: Self.V) -> Bool:
        return False

    def missing[
        C: PreparedCodec, P: ErrorPolicy
    ](
        self,
        owner: FieldRef[Self],
        codec: C,
        var context: Optional[ParseContext],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.X, Self.D],
    ) -> Effect[Self.V, Self.X, Self.D]:
        comptime assert P.Error == Self.X
        var issue = SchemaIssue(SchemaIssueKind.missing_field)
        return Effect[Self.V, Self.X, Self.D].from_exit_once_with_storage(
            construction,
            Exit[Self.V, Self.X].failure(
                FailureReason[Self.X].expected(
                    rebind_var[Self.X](errors.value().map(issue^))
                )
            ),
        )


@fieldwise_init
struct _OptionalCall[Policy: FieldPolicy](Movable, UnsafeAuditedCapture):
    var owner: FieldRef[Self.Policy]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Policy]()


def _optional_call[
    A: Movable & Deinitable,
    X: Movable & Deinitable,
    D: HasMemory,
    F: def() -> A,
    O: def(A) -> Bool,
](
    capture: _OptionalCall[OptionalField[A, X, D, F, O]], mut environment: D
) -> Outcome[A, X]:
    return Outcome[A, X].success(capture.owner.value().factory())


struct OptionalField[
    V: Movable & Deinitable,
    X: Movable & Deinitable,
    D: HasMemory,
    F: def() -> V,
    O: def(V) -> Bool,
](FieldPolicy):
    comptime A = Self.V
    comptime Error = Self.X
    comptime Env = Self.D
    comptime required = False
    comptime conditional = True
    var factory: Self.F
    var omission: Self.O
    var metadata: Optional[JsonValue]

    def __init__(
        out self,
        var factory: Self.F,
        var omission: Self.O,
        var annotation: Optional[JsonValue] = None,
    ):
        self.factory = factory^
        self.omission = omission^
        self.metadata = annotation^

    def annotation(self) raises MemoryError -> Optional[JsonValue]:
        if self.metadata:
            return self.metadata.value().try_clone()
        return None

    def omit(self, value: Self.V) -> Bool:
        return self.omission(value)

    def missing[
        C: PreparedCodec, P: ErrorPolicy
    ](
        self,
        owner: FieldRef[Self],
        codec: C,
        var context: Optional[ParseContext],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.X, Self.D],
    ) -> Effect[Self.V, Self.X, Self.D]:
        try:
            var capture = _OptionalCall[Self](owner.try_clone())
            return Effect[Self.V, Self.X, Self.D]._leaf_with_storage[
                _OptionalCall[Self],
                _optional_call[Self.V, Self.X, Self.D, Self.F, Self.O],
            ](construction, capture^)
        except error:
            return Effect[Self.V, Self.X, Self.D].construction_refused(
                construction, error^
            )


struct EffectOptionalField[
    V: Movable & Deinitable,
    X: Movable & Deinitable,
    D: HasMemory,
    F: def() -> Effect[V, X, D],
    O: def(V) -> Bool,
](FieldPolicy):
    comptime A = Self.V
    comptime Error = Self.X
    comptime Env = Self.D
    comptime required = False
    comptime conditional = True
    var factory: Self.F
    var omission: Self.O
    var metadata: Optional[JsonValue]

    def __init__(
        out self,
        var factory: Self.F,
        var omission: Self.O,
        var annotation: Optional[JsonValue] = None,
    ):
        self.factory = factory^
        self.omission = omission^
        self.metadata = annotation^

    def annotation(self) raises MemoryError -> Optional[JsonValue]:
        if self.metadata:
            return self.metadata.value().try_clone()
        return None

    def omit(self, value: Self.V) -> Bool:
        return self.omission(value)

    def missing[
        C: PreparedCodec, P: ErrorPolicy
    ](
        self,
        owner: FieldRef[Self],
        codec: C,
        var context: Optional[ParseContext],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.X, Self.D],
    ) -> Effect[Self.V, Self.X, Self.D]:
        # The enclosing decode continuation invokes this exactly once on absence.
        return self.factory()


trait DefaultValidator(Deinitable, Movable):
    comptime A: Movable & Deinitable
    comptime Error: Movable & Deinitable

    def validate[
        C: PreparedCodec
    ](
        self, value: Self.A, mut context: Optional[ParseContext], codec: C
    ) raises Self.Error:
        ...


@fieldwise_init
struct ChildDefaultValidator[V: Movable & Deinitable, X: Movable & Deinitable](
    DefaultValidator
):
    comptime A = Self.V
    comptime Error = Self.X

    def validate[
        C: PreparedCodec
    ](
        self, value: Self.V, mut context: Optional[ParseContext], codec: C
    ) raises Self.X:
        comptime assert C.A == Self.V
        comptime assert C.Error == Self.X
        try:
            codec.validate_default_ref(rebind[C.A](value), context)
        except error:
            raise rebind_var[Self.X](error^)


@fieldwise_init
struct ContextDefaultValidator[
    V: Movable & Deinitable,
    X: Movable & Deinitable,
    Check: def(V, mut Optional[ParseContext]) raises X -> None,
](DefaultValidator):
    comptime A = Self.V
    comptime Error = Self.X
    var callback: Self.Check

    def validate[
        C: PreparedCodec
    ](
        self, value: Self.V, mut context: Optional[ParseContext], codec: C
    ) raises Self.X:
        self.callback(value, context)


@fieldwise_init
struct _DefaultCheck[Policy: FieldPolicy, C: PreparedCodec](
    Movable, UnsafeAuditedCapture
):
    var owner: FieldRef[Self.Policy]
    var codec: Self.C
    var context: Optional[ParseContext]
    var construction: EffectConstruction[Self.Policy.Error, Self.Policy.Env]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Policy]()
        require_owned_capture[Self.C]()


@fieldwise_init
struct _DefaultValue[Policy: FieldPolicy, C: PreparedCodec](
    Movable, UnsafeAuditedCapture
):
    var check: _DefaultCheck[Self.Policy, Self.C]
    var value: Self.Policy.A

    def into_parts(
        deinit self,
    ) -> Tuple[_DefaultCheck[Self.Policy, Self.C], Self.Policy.A]:
        return self.check^, self.value^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Policy]()
        require_owned_capture[Self.C]()
        require_owned_capture[Self.Policy.A]()


def _validate_default[
    V: Movable & Deinitable,
    X: Movable & Deinitable,
    D: HasMemory,
    F: def() -> Effect[V, X, D],
    Validator: DefaultValidator,
    C: PreparedCodec,
](
    var capture: _DefaultValue[Defaulted[V, X, D, F, Validator], C],
    mut environment: D,
) -> BoundedExit[V, X, 0]:
    var check, value = capture^.into_parts()
    comptime assert C.A == V
    comptime assert C.Error == X
    comptime assert Validator.A == V
    comptime assert Validator.Error == X
    try:
        check.owner.value().validator.validate(
            rebind[Validator.A](value), check.context, check.codec
        )
    except error:
        return BoundedExit[V, X, 0].failure(
            BoundedFailureReason[X, 0].expected(rebind_var[X](error^))
        )
    return BoundedExit[V, X, 0].success(value^)


def _check_default[
    V: Movable & Deinitable,
    X: Movable & Deinitable,
    D: HasMemory,
    F: def() -> Effect[V, X, D],
    Check: DefaultValidator,
    C: PreparedCodec,
](
    capture: _DefaultCheck[Defaulted[V, X, D, F, Check], C],
    var value: V,
    mut environment: D,
) -> Effect[V, X, D]:
    comptime Policy = Defaulted[V, X, D, F, Check]
    try:
        var held = _DefaultCheck[Policy, C](
            capture.owner.try_clone(),
            capture.codec.try_clone(),
            None,
            capture.construction.try_clone(),
        )
        if capture.context:
            held.context = capture.context.value().try_clone()
        return Effect[
            Policy.A, Policy.Error, Policy.Env
        ].leaf_once_bounded_with_storage[
            _DefaultValue[Policy, C],
            0,
            _validate_default[
                Policy.A,
                Policy.Error,
                Policy.Env,
                Policy.Factory,
                Policy.Validator,
                C,
            ],
        ](
            capture.construction, _DefaultValue[Policy, C](held^, value^)
        )
    except error:
        return Effect[Policy.A, Policy.Error, Policy.Env].construction_refused(
            capture.construction, error^
        )


struct Defaulted[
    V: Movable & Deinitable,
    X: Movable & Deinitable,
    D: HasMemory,
    F: def() -> Effect[V, X, D],
    Check: DefaultValidator,
](FieldPolicy):
    comptime A = Self.V
    comptime Error = Self.X
    comptime Env = Self.D
    comptime Factory = Self.F
    comptime Validator = Self.Check
    comptime required = False
    comptime conditional = False
    var factory: Self.F
    var validator: Self.Check
    var metadata: Optional[JsonValue]

    def __init__(
        out self,
        var factory: Self.F,
        var validator: Self.Check,
        var annotation: Optional[JsonValue] = None,
    ):
        self.factory = factory^
        self.validator = validator^
        self.metadata = annotation^

    def annotation(self) raises MemoryError -> Optional[JsonValue]:
        if self.metadata:
            return self.metadata.value().try_clone()
        return None

    def omit(self, value: Self.V) -> Bool:
        return False

    def missing[
        C: PreparedCodec, P: ErrorPolicy
    ](
        self,
        owner: FieldRef[Self],
        codec: C,
        var context: Optional[ParseContext],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.X, Self.D],
    ) -> Effect[Self.V, Self.X, Self.D]:
        try:
            var check = _DefaultCheck[Self, C](
                owner.try_clone(),
                codec.try_clone(),
                context^,
                construction.try_clone(),
            )
            var program = self.factory()
            return program^.flat_map_with_storage[
                _DefaultCheck[Self, C],
                Self.V,
                _check_default[Self.V, Self.X, Self.D, Self.F, Self.Check, C],
            ](construction, check^)
        except error:
            return Effect[Self.V, Self.X, Self.D].construction_refused(
                construction, error^
            )
