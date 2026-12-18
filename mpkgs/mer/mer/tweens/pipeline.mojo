"""Compile-time monomorphized `thin` Pyramid tween pipeline builders and topological-order
verifiers for `@mpkgs/mer` (`mer.tweens.pipeline`).

Composes arbitrary env-first lazy tween chains at compile time with zero vtables, zero heap
closures, and full LLVM inlining:
- `apply_tween`, `apply_tweens_1`..`apply_tweens_4`
- `TweenBound`, `TweenPipeline1`..`TweenPipeline4`
- `TweenPipelineWithExcview` (`INGRESS -> Outer -> EXCVIEW -> Inner -> MAIN`)
- Fluent arbitrary-depth `MerTweenPipeline` / `pipe_tweens`
- `assert_tween_pipeline_matches_config` + `TweenOrder0`..`TweenOrder4` + `sorted_tween_specs`
  verifying compile-time topological order via `mer.config.toposort.sort_tweens` and
  `resolve_explicit_tweens`.
"""

from effect import Effect, HasMemory
from ..config import (
    ACTION_TWEEN,
    EmptyPath,
    HasMerRequest,
    MerActionSpec,
    MerConfigSpec,
    PathList,
    PathSegmentSpec,
    PushPath,
    TOPO_ERR_CYCLE,
    TOPO_ERR_MISSING_OVER,
    TOPO_ERR_MISSING_UNDER,
    assert_valid_explicit_tweens,
    count_active_actions_of_kind,
    has_explicit_tweens,
    resolve_conflicts,
    resolve_explicit_tweens,
    sort_tweens,
    static_str_eq,
)
from ..http import MerError, MerResponse
from ..views import MerCallableTween, MerEnvHandler, MerTweenFactory
from .excview import (
    ExceptionResolverFn,
    SyncExceptionRecoveryFn,
    excview_tween,
    excview_tween_with_resolver,
    excview_tween_with_sync,
)
from .tween import EXCVIEW, MerTweenFn, TweenSpec


# ---------------------------------------------------------------------------
# 1. Compile-Time `thin` Tween Application Functions (`apply_tween`, `apply_tweens_1..4`)
# ---------------------------------------------------------------------------


def apply_tween[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    Tween: MerTweenFn[E, R],
    Next: MerEnvHandler[E, R],
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Bind one `thin` tween `Tween` around `Next` at compile time (`Tween(env, Next)`).
    """
    return Tween(env, Next)


def apply_tweens_1[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    T1: MerTweenFn[E, R],
    Main: MerEnvHandler[E, R],
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Apply 1 `thin` tween around `Main` (`INGRESS -> T1 -> MAIN`)."""
    return T1(env, Main)


def apply_tweens_2[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    T1: MerTweenFn[E, R],
    T2: MerTweenFn[E, R],
    Main: MerEnvHandler[E, R],
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Apply 2 `thin` tweens around `Main` (`INGRESS -> T1 -> T2 -> MAIN`)."""
    return T1(env, apply_tweens_1[E, R, T2, Main])


def apply_tweens_3[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    T1: MerTweenFn[E, R],
    T2: MerTweenFn[E, R],
    T3: MerTweenFn[E, R],
    Main: MerEnvHandler[E, R],
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Apply 3 `thin` tweens around `Main` (`INGRESS -> T1 -> T2 -> T3 -> MAIN`).
    """
    return T1(env, apply_tweens_2[E, R, T2, T3, Main])


def apply_tweens_4[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    T1: MerTweenFn[E, R],
    T2: MerTweenFn[E, R],
    T3: MerTweenFn[E, R],
    T4: MerTweenFn[E, R],
    Main: MerEnvHandler[E, R],
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Apply 4 `thin` tweens around `Main` (`INGRESS -> T1 -> T2 -> T3 -> T4 -> MAIN`).
    """
    return T1(env, apply_tweens_3[E, R, T2, T3, T4, Main])


# ---------------------------------------------------------------------------
# 2. Zero-Sized Monomorphized Tween Chain Structs (`TweenBound`, `TweenPipeline1..4`)
# ---------------------------------------------------------------------------


struct TweenBound[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    Tween: MerTweenFn[E, R],
    Next: MerEnvHandler[E, R],
](Copyable, ImplicitlyCopyable, Movable):
    """Zero-vtable compile-time binding of one `thin` tween around `Next`."""

    comptime Handler: MerEnvHandler[Self.E, Self.R] = apply_tween[
        Self.E, Self.R, Self.Tween, Self.Next
    ]

    def __init__(out self):
        pass

    @staticmethod
    def call(mut env: Self.R) -> Effect[MerResponse, MerError[Self.E], Self.R]:
        return Self.Tween(env, Self.Next)


struct TweenPipeline1[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    T1: MerTweenFn[E, R],
    Main: MerEnvHandler[E, R],
](Copyable, ImplicitlyCopyable, Movable):
    """Zero-vtable monomorphized 1-tween chain (`INGRESS -> T1 -> MAIN`)."""

    comptime Handler: MerEnvHandler[Self.E, Self.R] = apply_tweens_1[
        Self.E, Self.R, Self.T1, Self.Main
    ]

    def __init__(out self):
        pass

    @staticmethod
    def call(mut env: Self.R) -> Effect[MerResponse, MerError[Self.E], Self.R]:
        return Self.T1(env, Self.Main)


struct TweenPipeline2[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    T1: MerTweenFn[E, R],
    T2: MerTweenFn[E, R],
    Main: MerEnvHandler[E, R],
](Copyable, ImplicitlyCopyable, Movable):
    """Zero-vtable monomorphized 2-tween chain (`INGRESS -> T1 -> T2 -> MAIN`).
    """

    comptime Handler: MerEnvHandler[Self.E, Self.R] = apply_tweens_2[
        Self.E, Self.R, Self.T1, Self.T2, Self.Main
    ]

    def __init__(out self):
        pass

    @staticmethod
    def call(mut env: Self.R) -> Effect[MerResponse, MerError[Self.E], Self.R]:
        return Self.T1(env, apply_tweens_1[Self.E, Self.R, Self.T2, Self.Main])


struct TweenPipeline3[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    T1: MerTweenFn[E, R],
    T2: MerTweenFn[E, R],
    T3: MerTweenFn[E, R],
    Main: MerEnvHandler[E, R],
](Copyable, ImplicitlyCopyable, Movable):
    """Zero-vtable monomorphized 3-tween chain (`INGRESS -> T1 -> T2 -> T3 -> MAIN`).
    """

    comptime Handler: MerEnvHandler[Self.E, Self.R] = apply_tweens_3[
        Self.E, Self.R, Self.T1, Self.T2, Self.T3, Self.Main
    ]

    def __init__(out self):
        pass

    @staticmethod
    def call(mut env: Self.R) -> Effect[MerResponse, MerError[Self.E], Self.R]:
        return Self.T1(
            env, apply_tweens_2[Self.E, Self.R, Self.T2, Self.T3, Self.Main]
        )


struct TweenPipeline4[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    T1: MerTweenFn[E, R],
    T2: MerTweenFn[E, R],
    T3: MerTweenFn[E, R],
    T4: MerTweenFn[E, R],
    Main: MerEnvHandler[E, R],
](Copyable, ImplicitlyCopyable, Movable):
    """Zero-vtable monomorphized 4-tween chain (`INGRESS -> T1 -> T2 -> T3 -> T4 -> MAIN`).
    """

    comptime Handler: MerEnvHandler[Self.E, Self.R] = apply_tweens_4[
        Self.E, Self.R, Self.T1, Self.T2, Self.T3, Self.T4, Self.Main
    ]

    def __init__(out self):
        pass

    @staticmethod
    def call(mut env: Self.R) -> Effect[MerResponse, MerError[Self.E], Self.R]:
        return Self.T1(
            env,
            apply_tweens_3[
                Self.E, Self.R, Self.T2, Self.T3, Self.T4, Self.Main
            ],
        )


struct TweenPipelineWithExcview[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    OuterTween: MerTweenFn[E, R],
    ExcViewTween: MerTweenFn[E, R],
    InnerTween: MerTweenFn[E, R],
    Main: MerEnvHandler[E, R],
](Copyable, ImplicitlyCopyable, Movable):
    """Canonical Pyramid `INGRESS -> Outer -> EXCVIEW -> Inner -> MAIN` monomorphizer."""

    comptime Handler: MerEnvHandler[Self.E, Self.R] = apply_tweens_3[
        Self.E,
        Self.R,
        Self.OuterTween,
        Self.ExcViewTween,
        Self.InnerTween,
        Self.Main,
    ]

    def __init__(out self):
        pass

    @staticmethod
    def call(mut env: Self.R) -> Effect[MerResponse, MerError[Self.E], Self.R]:
        return Self.OuterTween(
            env,
            apply_tweens_2[
                Self.E, Self.R, Self.ExcViewTween, Self.InnerTween, Self.Main
            ],
        )


# ---------------------------------------------------------------------------
# 3. Arbitrary-Depth Fluent Compile-Time Tween Pipeline (`MerTweenPipeline`)
# ---------------------------------------------------------------------------


struct MerTweenPipeline[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    HandlerFn: MerEnvHandler[E, R],
](Copyable, ImplicitlyCopyable, Movable):
    """Arbitrary-depth zero-vtable compile-time Pyramid tween pipeline builder."""

    comptime Handler: MerEnvHandler[Self.E, Self.R] = Self.HandlerFn

    def __init__(out self):
        pass

    @staticmethod
    def call(mut env: Self.R) -> Effect[MerResponse, MerError[Self.E], Self.R]:
        return Self.HandlerFn(env)

    def wrap[
        Tween: MerTweenFn[Self.E, Self.R]
    ](self) -> MerTweenPipeline[
        Self.E,
        Self.R,
        apply_tween[Self.E, Self.R, Tween, Self.HandlerFn],
    ]:
        """Wrap the current pipeline in an outer `thin` tween closer to `INGRESS`.
        """
        return MerTweenPipeline[
            Self.E,
            Self.R,
            apply_tween[Self.E, Self.R, Tween, Self.HandlerFn],
        ]()

    def with_excview(
        self,
    ) -> MerTweenPipeline[
        Self.E,
        Self.R,
        apply_tween[
            Self.E, Self.R, excview_tween[Self.E, Self.R], Self.HandlerFn
        ],
    ]:
        """Wrap the current pipeline in the default built-in `excview_tween`."""
        return MerTweenPipeline[
            Self.E,
            Self.R,
            apply_tween[
                Self.E, Self.R, excview_tween[Self.E, Self.R], Self.HandlerFn
            ],
        ]()

    def with_excview_sync[
        recover: SyncExceptionRecoveryFn[Self.E]
    ](self) -> MerTweenPipeline[
        Self.E,
        Self.R,
        apply_tween[
            Self.E,
            Self.R,
            excview_tween_with_sync[Self.E, Self.R, recover],
            Self.HandlerFn,
        ],
    ]:
        """Wrap the current pipeline in a sync-recovery `EXCVIEW` tween."""
        return MerTweenPipeline[
            Self.E,
            Self.R,
            apply_tween[
                Self.E,
                Self.R,
                excview_tween_with_sync[Self.E, Self.R, recover],
                Self.HandlerFn,
            ],
        ]()

    def with_excview_resolver[
        resolver: ExceptionResolverFn[Self.E, Self.R]
    ](self) -> MerTweenPipeline[
        Self.E,
        Self.R,
        apply_tween[
            Self.E,
            Self.R,
            excview_tween_with_resolver[Self.E, Self.R, resolver],
            Self.HandlerFn,
        ],
    ]:
        """Wrap the current pipeline in an effectful `ExceptionResolverFn` `EXCVIEW` tween.
        """
        return MerTweenPipeline[
            Self.E,
            Self.R,
            apply_tween[
                Self.E,
                Self.R,
                excview_tween_with_resolver[Self.E, Self.R, resolver],
                Self.HandlerFn,
            ],
        ]()


def pipe_tweens[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    Main: MerEnvHandler[E, R],
]() -> MerTweenPipeline[E, R, Main]:
    """Start a fluent compile-time `MerTweenPipeline` anchored at `Main`."""
    return MerTweenPipeline[E, R, Main]()


# ---------------------------------------------------------------------------
# 4. Compile-Time Topological / Explicit Order Verification
# ---------------------------------------------------------------------------

comptime TweenOrder0 = EmptyPath
comptime TweenOrder1[T0: StaticString] = PushPath[EmptyPath, T0]
comptime TweenOrder2[T0: StaticString, T1: StaticString] = PushPath[
    PushPath[EmptyPath, T0], T1
]
comptime TweenOrder3[
    T0: StaticString, T1: StaticString, T2: StaticString
] = PushPath[PushPath[PushPath[EmptyPath, T0], T1], T2]
comptime TweenOrder4[
    T0: StaticString, T1: StaticString, T2: StaticString, T3: StaticString
] = PushPath[PushPath[PushPath[PushPath[EmptyPath, T0], T1], T2], T3]


def assert_configured_tweens_valid[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
]():
    """Compile-time verification (Negative Proof #54): EVERY active `ACTION_TWEEN` target
    MUST conform to `MerCallableTween` or `MerTweenFactory` AND match `(E, R)` — zero silent skips!
    """
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_TWEEN:
            comptime if resolved.is_active(i):
                comptime Target = flat[i].TargetType
                comptime is_callable = conforms_to(Target, MerCallableTween)
                comptime is_factory = conforms_to(Target, MerTweenFactory)
                comptime assert is_callable or is_factory, (
                    "TweenConfigError: registered tween target must conform to"
                    " MerCallableTween or MerTweenFactory"
                )
                comptime if is_callable:
                    comptime assert Target.Env == R, (
                        "TweenConfigError: registered MerCallableTween Env does"
                        " not match application environment R"
                    )
                    comptime assert Target.Err == E, (
                        "TweenConfigError: registered MerCallableTween Err does"
                        " not match application error E"
                    )
                elif is_factory:
                    comptime assert Target.Env == R, (
                        "TweenConfigError: registered MerTweenFactory Env does"
                        " not match application environment R"
                    )
                    comptime assert Target.Err == E, (
                        "TweenConfigError: registered MerTweenFactory Err does"
                        " not match application error E"
                    )


def assert_tween_pipeline_matches_config[Cfg: MerConfigSpec]():
    """Verify at compile time that all active tweens (explicit or implicit) in `Cfg`
    have a valid, acyclic ordering relative to `(INGRESS, EXCVIEW, MAIN)`.
    """
    assert_valid_explicit_tweens[Cfg.ActionsType]()
    comptime sorted = sort_tweens[Cfg.ActionsType]()
    comptime active_count = count_active_actions_of_kind[
        Cfg.ActionsType, ACTION_TWEEN
    ]()
    comptime assert (
        sorted.status != TOPO_ERR_MISSING_OVER
    ), "TweenPipelineError: tween `over=` references an unknown tween or anchor"
    comptime assert sorted.status != TOPO_ERR_MISSING_UNDER, (
        "TweenPipelineError: tween `under=` references an unknown tween or"
        " anchor"
    )
    comptime assert (
        sorted.status != TOPO_ERR_CYCLE
    ), "TweenPipelineError: tween ordering constraints contain a cycle"
    comptime assert (
        sorted.is_ok()
    ), "TweenPipelineError: topological sort of configured tweens failed"
    comptime assert sorted.sorted_count == active_count, (
        "TweenPipelineError: sorted tween count does not match active"
        " configured tween count"
    )


def assert_tween_pipeline_matches_config[
    Cfg: MerConfigSpec, ExpectedOrder: PathList
]():
    """Verify at compile time that `ExpectedOrder` (from outermost `INGRESS` toward `MAIN`)
    matches the exact topological sort produced by `sort_tweens[Cfg.ActionsType]()`.
    """
    assert_tween_pipeline_matches_config[Cfg]()
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime sorted = sort_tweens[Cfg.ActionsType]()
    comptime expected = TypeList[
        Trait=PathSegmentSpec, ExpectedOrder.segment_types()
    ]()
    comptime assert sorted.sorted_count == len(expected), (
        "TweenPipelineError: tween pipeline length does not match active"
        " configured tween count"
    )
    comptime for k in range(len(expected)):
        comptime if k < sorted.sorted_count:
            comptime act_idx = sorted.sorted_action_indices[k]
            comptime assert act_idx >= 0 and act_idx < len(
                flat
            ), "TweenPipelineError: invalid sorted tween action index"
            comptime if act_idx >= 0 and act_idx < len(flat):
                comptime assert static_str_eq(
                    flat[act_idx].Name, expected[k].SegmentValue
                ), (
                    "TweenPipelineError: tween pipeline order does not match"
                    " topological sort of Configurator"
                )


def sorted_tween_specs[Cfg: MerConfigSpec]() -> List[TweenSpec]:
    """Materialize all active `TweenSpec`s from `Cfg` in effective execution order
    (honoring `set_explicit_tweens[...]` if set, otherwise implicit topological sort).
    """
    assert_tween_pipeline_matches_config[Cfg]()
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    var out = List[TweenSpec]()
    comptime if has_explicit_tweens[Cfg.ActionsType]():
        comptime plan = resolve_explicit_tweens[Cfg.ActionsType]()
        comptime for k in range(plan.count):
            comptime act_idx = plan.action_indices[k]
            comptime if act_idx == -2:
                out.append(TweenSpec.from_static(EXCVIEW))
            elif act_idx >= 0 and act_idx < len(flat):
                out.append(
                    TweenSpec.from_static(
                        flat[act_idx].Name,
                        flat[act_idx].OverAnchor,
                        flat[act_idx].UnderAnchor,
                    )
                )
    else:
        comptime sorted = sort_tweens[Cfg.ActionsType]()
        comptime for k in range(sorted.sorted_count):
            comptime act_idx = sorted.sorted_action_indices[k]
            comptime if act_idx >= 0 and act_idx < len(flat):
                out.append(
                    TweenSpec.from_static(
                        flat[act_idx].Name,
                        flat[act_idx].OverAnchor,
                        flat[act_idx].UnderAnchor,
                    )
                )
    return out^
