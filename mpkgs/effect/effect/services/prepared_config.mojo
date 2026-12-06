"""Owned prepared configuration descriptions in the source-selected error family."""
from .config import (
    ConfigPath,
    ConfigError,
    PreparedConfigStore,
    PreparedMemoryConfigSource,
    PreparedConfigSource,
    HasPreparedConfigSource,
)
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.capture import require_owned_capture
from ..core.outcome import Outcome, FailureReason, Refusal
from ..core.computation import Exit
from ..schema.context import ParseContext, SchemaPolicy
from ..schema.context_pool import PreparedParseContextPool
from ..schema.prepared_codec import PreparedCodec
from ..schema.json import JsonValue
from ..schema.issue import SchemaIssue, SchemaIssueKind
from ..schema.validation import check_prepared_json
from ..memory.storage import MemoryError, PreparedMemory, SharedSlot


comptime PreparedConfigFailure[D: HasPreparedConfigSource] = ConfigError[
    D.PreparedSource.SourceError
]
comptime PreparedConfigLoadError[
    D: HasPreparedConfigSource
] = D.PreparedSource.LoadError


@fieldwise_init
struct _StoreDefinition[S: PreparedConfigStore, M: Movable & Deinitable](
    Movable
):
    var store: Self.S
    var mapper: Self.M


@fieldwise_init
struct _StoreLookup[S: PreparedConfigStore, M: Movable & Deinitable](Movable):
    var definition: SharedSlot[_StoreDefinition[Self.S, Self.M]]
    var path: ConfigPath

    def take_parts(
        deinit self,
    ) -> Tuple[SharedSlot[_StoreDefinition[Self.S, Self.M]], ConfigPath]:
        return (self.definition^, self.path^)


def _get_store[
    S: PreparedConfigStore,
    M: Movable & Deinitable,
    X: Movable & Deinitable,
    mapper: def(M, var ConfigError[S.Error]) thin -> X,
    R: HasMemory,
](
    var capture: _StoreLookup[S, M],
    mut environment: R,
) -> Exit[
    Optional[JsonValue], X
]:
    var definition, path = capture^.take_parts()
    try:
        return Exit[Optional[JsonValue], X].success(
            definition.value().store.try_get(path)
        )
    except error:
        return Exit[Optional[JsonValue], X].failure(
            FailureReason[X].expected(
                mapper(
                    definition.value().mapper,
                    ConfigError[S.Error](
                        kind=.source, path=path^, source=error^
                    ),
                )
            )
        )


struct PreparedConfigStoreSource[
    S: PreparedConfigStore,
    X: Movable & Deinitable,
    M: Movable & Deinitable,
    mapper: def(M, var ConfigError[S.Error]) thin -> X,
](HasPreparedConfigSource, PreparedConfigSource):
    comptime SourceError = Self.S.Error
    comptime LoadError = Self.X
    comptime PreparedSource = Self
    var _definition: SharedSlot[_StoreDefinition[Self.S, Self.M]]

    def __init__(
        out self,
        var store: Self.S,
        var capture: Self.M,
        controls: PreparedMemory,
    ) raises MemoryError:
        require_owned_capture[Self.S]()
        require_owned_capture[Self.M]()
        require_owned_capture[Self.X]()
        self._definition = (
            controls.reserve[_StoreDefinition[Self.S, Self.M]]()
            .initialize(_StoreDefinition[Self.S, Self.M](store^, capture^))
            .share()
        )

    def __init__(
        out self,
        *,
        var definition: SharedSlot[_StoreDefinition[Self.S, Self.M]],
    ):
        self._definition = definition^

    def try_clone(self) raises MemoryError -> Self:
        return Self(definition=self._definition.try_clone())

    def prepared_config_source(ref self) -> ref[self] Self:
        return self

    def load[
        R: HasMemory
    ](
        self, var path: ConfigPath, construction: EffectConstruction[Self.X, R]
    ) -> Effect[Optional[JsonValue], Self.X, R]:
        try:
            var capture = _StoreLookup[Self.S, Self.M](
                self._definition.try_clone(), path^
            )
            return Effect[
                Optional[JsonValue], Self.X, R
            ].leaf_once_reason_with_storage[
                _StoreLookup[Self.S, Self.M],
                _get_store[Self.S, Self.M, Self.X, Self.mapper, R],
            ](
                construction, capture^
            )
        except error:
            return Effect[Optional[JsonValue], Self.X, R].construction_refused(
                construction, error^
            )


@fieldwise_init
struct _PreparedDefinition[C: PreparedCodec, M: Movable & Deinitable](Movable):
    var path: ConfigPath
    var codec: Self.C
    var contexts: PreparedParseContextPool
    var policy: SchemaPolicy
    var mapper: Self.M


trait _PreparedLoader(Deinitable, Movable):
    comptime A: Movable & Deinitable
    comptime CodecType: PreparedCodec
    comptime Error: Movable & Deinitable
    comptime Environment: HasMemory & HasPreparedConfigSource

    def try_clone(self) raises MemoryError -> Self:
        ...

    def path(ref self) -> ref[self] ConfigPath:
        ...

    def codec(ref self) -> ref[self] Self.CodecType:
        ...

    def input(
        self, construction: EffectConstruction[Self.Error, Self.Environment]
    ) -> Exit[_PreparedInput[Self], Self.Error]:
        ...

    def map_error(
        self,
        var error: ConfigError[Self.Environment.PreparedSource.SourceError],
    ) -> Self.Error:
        ...

    def start(
        self,
        var value: Optional[JsonValue],
        var context: ParseContext,
        construction: EffectConstruction[Self.Error, Self.Environment],
    ) -> Effect[Self.A, Self.Error, Self.Environment]:
        ...


@fieldwise_init
struct _PreparedInput[L: _PreparedLoader](Movable):
    var loader: Self.L
    var context: ParseContext
    var construction: EffectConstruction[Self.L.Error, Self.L.Environment]


@fieldwise_init
struct _PreparedSeed[L: _PreparedLoader](Movable):
    var loader: Self.L
    var construction: EffectConstruction[Self.L.Error, Self.L.Environment]


def _unit(input: NoneType) -> NoneType:
    return None


def _start_prepared[
    L: _PreparedLoader
](
    seed: _PreparedSeed[L], var value: NoneType, mut environment: L.Environment
) -> Effect[L.A, L.Error, L.Environment]:
    var selected: EffectConstruction[L.Error, L.Environment]
    try:
        selected = EffectConstruction[L.Error, L.Environment].from_environment(
            environment, seed.construction._on_memory
        )
    except error:
        return Effect[L.A, L.Error, L.Environment].construction_refused(
            seed.construction, error^
        )
    var input: _PreparedInput[L]
    try:
        input = seed.loader.input(selected).take()
    except reason:
        return Effect[L.A, L.Error, L.Environment].from_exit_once_with_storage(
            selected, Exit[L.A, L.Error].failure(reason^)
        )
    try:
        var path = input.loader.path().try_clone()
        comptime assert (
            L.Error == L.Environment.PreparedSource.LoadError
        ), "prepared source and codec share the root error"
        var clone = selected.try_clone()
        var exact = rebind_var[
            EffectConstruction[
                L.Environment.PreparedSource.LoadError, L.Environment
            ]
        ](clone^)
        var lookup = environment.prepared_config_source().load[L.Environment](
            path^, exact
        )
        var same = rebind_var[
            Effect[Optional[JsonValue], L.Error, L.Environment]
        ](lookup^)
        return same^.flat_map_with_storage[
            _PreparedInput[L], L.A, _after_prepared_lookup[L]
        ](selected, input^)
    except error:
        return Effect[L.A, L.Error, L.Environment].construction_refused(
            selected, error^
        )


def _after_prepared_lookup[
    L: _PreparedLoader
](
    capture: _PreparedInput[L],
    var value: Optional[JsonValue],
    mut environment: L.Environment,
) -> Effect[L.A, L.Error, L.Environment]:
    try:
        var context = capture.context.try_clone()
        return capture.loader.start(value^, context^, capture.construction)
    except error:
        return Effect[L.A, L.Error, L.Environment].construction_refused(
            capture.construction, error^
        )


def _load_prepared[
    L: _PreparedLoader
](
    loader: L, construction: EffectConstruction[L.Error, L.Environment]
) -> Effect[L.A, L.Error, L.Environment]:
    try:
        var seed = _PreparedSeed[L](
            loader.try_clone(), construction.try_clone()
        )
        var initial = Effect[
            NoneType, L.Error, L.Environment
        ].sync_with_storage[NoneType, _unit](construction, None)
        return initial^.flat_map_with_storage[
            _PreparedSeed[L], L.A, _start_prepared[L]
        ](construction, seed^)
    except error:
        return Effect[L.A, L.Error, L.Environment].construction_refused(
            construction, error^
        )


def _refused[X: Movable & Deinitable](error: MemoryError) -> FailureReason[X]:
    return FailureReason[X].refused(
        Refusal(error.requested, error.available, 1, error.code)
    )


def _default_error[
    M: Movable & Deinitable, S: Movable & Deinitable, X: Movable & Deinitable
](capture: M, var error: ConfigError[S]) -> X:
    comptime assert (
        X == ConfigError[S]
    ), "custom prepared error families supply new_mapped"
    return rebind_var[X](error^)


struct PreparedEffectConfig[
    C: PreparedCodec,
    R: HasMemory & HasPreparedConfigSource,
    M: Movable & Deinitable = NoneType,
    mapper: def(
        M, var ConfigError[R.PreparedSource.SourceError]
    ) thin -> C.Error = _default_error[
        M, R.PreparedSource.SourceError, C.Error
    ],
](_PreparedLoader):
    comptime A = Self.C.A
    comptime CodecType = Self.C
    comptime Error = Self.C.Error
    comptime Environment = Self.R
    var _definition: SharedSlot[_PreparedDefinition[Self.C, Self.M]]

    def __init__(
        out self,
        var path: ConfigPath,
        var codec: Self.C,
        var contexts: PreparedParseContextPool,
        policy: SchemaPolicy,
        var capture: Self.M,
        controls: PreparedMemory,
    ) raises MemoryError:
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "prepared configuration decodes managed JSON"
        comptime assert (
            Self.C.DecodeEnv == Self.R
        ), "prepared load requires only the codec decode environment"
        comptime assert (
            Self.C.Error == Self.R.PreparedSource.LoadError
        ), "prepared codec and source share the selected root error"
        require_owned_capture[Self.C]()
        require_owned_capture[Self.M]()
        require_owned_capture[Self.A]()
        self._definition = (
            controls.reserve[_PreparedDefinition[Self.C, Self.M]]()
            .initialize(
                _PreparedDefinition[Self.C, Self.M](
                    path^, codec^, contexts^, policy, capture^
                )
            )
            .share()
        )

    def __init__(
        out self,
        *,
        var definition: SharedSlot[_PreparedDefinition[Self.C, Self.M]],
    ):
        self._definition = definition^

    @staticmethod
    def new(
        var path: ConfigPath,
        var codec: Self.C,
        var contexts: PreparedParseContextPool,
        policy: SchemaPolicy,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        comptime assert (
            Self.M == NoneType
        ), "default conversion has no captured mapper"
        comptime assert (
            Self.Error == ConfigError[Self.R.PreparedSource.SourceError]
        ), "default conversion retains ConfigError"
        var none = None
        var capture = rebind_var[Self.M](none)
        return Self(path^, codec^, contexts^, policy, capture^, controls)

    @staticmethod
    def new_mapped(
        var path: ConfigPath,
        var codec: Self.C,
        var contexts: PreparedParseContextPool,
        policy: SchemaPolicy,
        var capture: Self.M,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(path^, codec^, contexts^, policy, capture^, controls)

    def try_clone(self) raises MemoryError -> Self:
        return Self(definition=self._definition.try_clone())

    def path(ref self) -> ref[self] ConfigPath:
        ref path = self._definition.value().path
        return Pointer[ConfigPath, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=path))
        )[]

    def codec(ref self) -> ref[self] Self.C:
        ref codec = self._definition.value().codec
        return Pointer[Self.C, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=codec))
        )[]

    def map_error(
        self, var error: ConfigError[Self.R.PreparedSource.SourceError]
    ) -> Self.Error:
        return Self.mapper(self._definition.value().mapper, error^)

    def input(
        self, construction: EffectConstruction[Self.Error, Self.R]
    ) -> Exit[_PreparedInput[Self], Self.Error]:
        var path: ConfigPath
        try:
            path = self.path().try_clone()
        except error:
            return Exit[_PreparedInput[Self], Self.Error].failure(
                _refused[Self.Error](error)
            )
        var context: ParseContext
        try:
            context = self._definition.value().contexts.try_json_context(
                self._definition.value().policy
            )
        except error:
            return Exit[_PreparedInput[Self], Self.Error].failure(
                FailureReason[Self.Error].expected(
                    self.map_error(
                        ConfigError[Self.R.PreparedSource.SourceError](
                            kind=.invalid,
                            path=path^,
                            issue=SchemaIssue.backing(error),
                        )
                    )
                )
            )
        try:
            return Exit[_PreparedInput[Self], Self.Error].success(
                _PreparedInput[Self](
                    self.try_clone(), context^, construction.try_clone()
                )
            )
        except error:
            return Exit[_PreparedInput[Self], Self.Error].failure(
                _refused[Self.Error](error)
            )

    def start(
        self,
        var value: Optional[JsonValue],
        var context: ParseContext,
        construction: EffectConstruction[Self.Error, Self.R],
    ) -> Effect[Self.A, Self.Error, Self.R]:
        var path: ConfigPath
        try:
            path = self.path().try_clone()
        except error:
            return Effect[Self.A, Self.Error, Self.R].construction_refused(
                construction, error^
            )
        if not value:
            return Effect[
                Self.A, Self.Error, Self.R
            ].from_result_once_with_storage(
                construction,
                Outcome[Self.A, Self.Error].failure(
                    self.map_error(
                        ConfigError[Self.R.PreparedSource.SourceError](
                            kind=.missing, path=path^
                        )
                    )
                ),
            )
        var json = value.take()
        try:
            check_prepared_json(json, context)
        except issue:
            return Effect[
                Self.A, Self.Error, Self.R
            ].from_result_once_with_storage(
                construction,
                Outcome[Self.A, Self.Error].failure(
                    self.map_error(
                        ConfigError[Self.R.PreparedSource.SourceError](
                            kind=.invalid, path=path^, issue=issue^
                        )
                    )
                ),
            )
        var encoded = rebind_var[Self.C.Encoded](json^)
        comptime assert (
            Self.C.DecodeEnv == Self.R
        ), "prepared load uses the codec decode environment"
        var clone: EffectConstruction[Self.Error, Self.R]
        try:
            clone = construction.try_clone()
        except error:
            return Effect[Self.A, Self.Error, Self.R].construction_refused(
                construction, error^
            )
        var exact = rebind_var[
            EffectConstruction[Self.C.Error, Self.C.DecodeEnv]
        ](clone^)
        var recipe = self._definition.value().codec.decode(
            encoded^, context^, exact
        )
        return rebind_var[Effect[Self.A, Self.Error, Self.R]](recipe^)

    def load(
        self, construction: EffectConstruction[Self.Error, Self.R]
    ) -> Effect[Self.A, Self.Error, Self.R]:
        return _load_prepared[Self](self, construction)

    def with_default[
        D: Movable & Deinitable,
        make: def(D, EffectConstruction[Self.Error, Self.R]) thin -> Effect[
            Self.A, Self.Error, Self.R
        ],
    ](
        deinit self,
        var capture: D,
        controls: PreparedMemory,
    ) raises MemoryError -> PreparedEffectConfigWithDefault[Self, D, make]:
        require_owned_capture[D]()
        return PreparedEffectConfigWithDefault[Self, D, make](
            definition=controls.reserve[_PreparedDefault[Self, D]]()
            .initialize(_PreparedDefault[Self, D](self^, capture^))
            .share()
        )


from std.builtin.rebind import rebind_var


@fieldwise_init
struct _PreparedDefault[L: _PreparedLoader, D: Movable & Deinitable](Movable):
    var base: Self.L
    var capture: Self.D


@fieldwise_init
struct _PreparedValidation[C: PreparedCodec, R: HasMemory](Movable):
    var codec: Self.C
    var context: ParseContext
    var construction: EffectConstruction[Self.C.Error, Self.R]


@fieldwise_init
struct _OwnedPreparedDefault[C: PreparedCodec](Movable):
    var codec: Self.C
    var context: Optional[ParseContext]
    var value: Self.C.A

    def take_parts(
        deinit self,
    ) -> Tuple[Self.C, Optional[ParseContext], Self.C.A]:
        return self.codec^, self.context^, self.value^


def _validate_default_owned[
    C: PreparedCodec, R: HasMemory
](var input: _OwnedPreparedDefault[C], mut environment: R) -> Exit[
    C.A, C.Error
]:
    var codec, context, value = input^.take_parts()
    try:
        codec.validate_default_ref(value, context)
        return Exit[C.A, C.Error].success(value^)
    except error:
        return Exit[C.A, C.Error].failure(
            FailureReason[C.Error].expected(error^)
        )


def _validate_prepared_default[
    C: PreparedCodec, R: HasMemory
](
    capture: _PreparedValidation[C, R], var value: C.A, mut environment: R
) -> Effect[C.A, C.Error, R]:
    try:
        var input = _OwnedPreparedDefault[C](
            capture.codec.try_clone(), capture.context.try_clone(), value^
        )
        return Effect[C.A, C.Error, R].leaf_once_reason_with_storage[
            _OwnedPreparedDefault[C], _validate_default_owned[C, R]
        ](capture.construction, input^)
    except error:
        return Effect[C.A, C.Error, R].construction_refused(
            capture.construction, error^
        )


def _validate_for_loader[
    L: _PreparedLoader
](
    capture: _PreparedValidation[L.CodecType, L.Environment],
    var value: L.A,
    mut environment: L.Environment,
) -> Effect[L.A, L.Error, L.Environment]:
    comptime assert (
        L.A == L.CodecType.A and L.Error == L.CodecType.Error
    ), "prepared default preserves codec roles"
    var exact = rebind_var[L.CodecType.A](value^)
    var recipe = _validate_prepared_default[L.CodecType, L.Environment](
        capture, exact^, environment
    )
    return rebind_var[Effect[L.A, L.Error, L.Environment]](recipe^)


struct PreparedEffectConfigWithDefault[
    L: _PreparedLoader,
    D: Movable & Deinitable,
    make: def(D, EffectConstruction[L.Error, L.Environment]) thin -> Effect[
        L.A, L.Error, L.Environment
    ],
](_PreparedLoader):
    comptime A = Self.L.A
    comptime CodecType = Self.L.CodecType
    comptime Error = Self.L.Error
    comptime Environment = Self.L.Environment
    var _definition: SharedSlot[_PreparedDefault[Self.L, Self.D]]

    def __init__(
        out self,
        *,
        var definition: SharedSlot[_PreparedDefault[Self.L, Self.D]],
    ):
        self._definition = definition^

    def try_clone(self) raises MemoryError -> Self:
        return Self(definition=self._definition.try_clone())

    def path(ref self) -> ref[self] ConfigPath:
        ref path = self._definition.value().base.path()
        return Pointer[ConfigPath, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=path))
        )[]

    def codec(ref self) -> ref[self] Self.CodecType:
        ref codec = self._definition.value().base.codec()
        return Pointer[Self.CodecType, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=codec))
        )[]

    def map_error(
        self,
        var error: ConfigError[Self.Environment.PreparedSource.SourceError],
    ) -> Self.Error:
        return self._definition.value().base.map_error(error^)

    def input(
        self, construction: EffectConstruction[Self.Error, Self.Environment]
    ) -> Exit[_PreparedInput[Self], Self.Error]:
        var original: _PreparedInput[Self.L]
        try:
            original = self._definition.value().base.input(construction).take()
        except reason:
            return Exit[_PreparedInput[Self], Self.Error].failure(reason^)
        try:
            return Exit[_PreparedInput[Self], Self.Error].success(
                _PreparedInput[Self](
                    self.try_clone(),
                    original.context.try_clone(),
                    construction.try_clone(),
                )
            )
        except error:
            return Exit[_PreparedInput[Self], Self.Error].failure(
                _refused[Self.Error](error)
            )

    def start(
        self,
        var value: Optional[JsonValue],
        var context: ParseContext,
        construction: EffectConstruction[Self.Error, Self.Environment],
    ) -> Effect[Self.A, Self.Error, Self.Environment]:
        ref base = self._definition.value().base
        if value:
            return base.start(value^, context^, construction)
        try:
            comptime assert (
                Self.CodecType.Error == Self.Error
            ), "default validator uses the selected root error"
            var copy = construction.try_clone()
            var exact = rebind_var[
                EffectConstruction[Self.CodecType.Error, Self.Environment]
            ](copy^)
            var validation = _PreparedValidation[
                Self.CodecType, Self.Environment
            ](base.codec().try_clone(), context^, exact^)
            var recipe = Self.make(
                self._definition.value().capture, construction
            )
            return recipe^.flat_map_with_storage[
                _PreparedValidation[Self.CodecType, Self.Environment],
                Self.A,
                _validate_for_loader[Self.L],
            ](construction, validation^)
        except error:
            return Effect[
                Self.A, Self.Error, Self.Environment
            ].construction_refused(construction, error^)

    def load(
        self, construction: EffectConstruction[Self.Error, Self.Environment]
    ) -> Effect[Self.A, Self.Error, Self.Environment]:
        return _load_prepared[Self](self, construction)
