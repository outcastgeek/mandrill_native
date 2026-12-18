"""Pure-Mojo unit tests for `@mpkgs/mer` unified Pyramid `Configurator`, conflict resolution,
permissions & default permission, explicit tween ordering, `add_request_method(..., reify=True)`,
`mer_retry` + `mer_tm` include composition, `TopologicalSorter`, `Introspector`, auto-budget
carving + 0-leak proof, and conditional `MerEnv`.
"""

from std.testing import assert_equal, assert_false, assert_true
from effect import CACHE_LINE_ALIGNMENT, Effect, HasMAXTaskProvider, HasMemory
from asgi import ASGI_METHOD_GET
from effect_otel import HasOtel
from effect_sql import HasSqlClient, SqlTransactionMode
from effect_server_identity import HasIdentity
from effect_tracing import HasTracingMemory
from mer.config import (
    EmptyPath,
    HasMerRequest,
    MER_EXT_IDENTITY,
    MER_EXT_IDENTITY_SQL,
    MER_EXT_MAX_TASKS,
    MER_EXT_NONE,
    MER_EXT_OTEL,
    MER_EXT_SQL,
    MER_EXT_TRACING,
    MerBudgetProof,
    MerConfigSpec,
    MerEnv,
    MerReifiedMethodSlots,
    MerSegmentPlan,
    MerSlotLayout,
    MerSyncRequestMethodProvider,
    NO_PERMISSION_REQUIRED,
    PushPath,
    TWEEN_EXCVIEW,
    TWEEN_INGRESS,
    TWEEN_MAIN,
    carve_mer_segments,
    check_mer_zero_leaks,
    ext_active_segment_count,
    has_active_default_permission,
    is_registered_permission,
    required_root_bytes,
)
from mer.configurator import Configurator
from mer.http import MerError, MerRequest, MerResponse
from mer.includes import MerRetryPolicy, MerTmPolicy, mer_retry, mer_tm
from mer.security import AllowAllSecurityPolicy
from mer.testing import DummyTestEnv, MerDummyMemory
from mer.tweens import assert_configured_tweens_valid, sorted_tween_specs
from mer.views import MerCallableTween, MerEnvHandler, MerViewDeriver


struct _DummyViewA:
    pass


struct _DummyViewB:
    pass


struct _DummyViewOverride:
    pass


struct _DummyWrapperView:
    pass


struct _DummyCsvRenderer:
    pass


struct _TestTween1(Copyable, ImplicitlyCopyable, MerCallableTween, Movable):
    comptime Err = NoneType
    comptime Env = DummyTestEnv

    def __init__(out self):
        pass

    @staticmethod
    def apply(
        mut env: DummyTestEnv,
        next: MerEnvHandler[NoneType, DummyTestEnv],
    ) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
        return next(env)


struct _TestTween2(Copyable, ImplicitlyCopyable, MerCallableTween, Movable):
    comptime Err = NoneType
    comptime Env = DummyTestEnv

    def __init__(out self):
        pass

    @staticmethod
    def apply(
        mut env: DummyTestEnv,
        next: MerEnvHandler[NoneType, DummyTestEnv],
    ) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
        return next(env)


struct _TestTween3(Copyable, ImplicitlyCopyable, MerCallableTween, Movable):
    comptime Err = NoneType
    comptime Env = DummyTestEnv

    def __init__(out self):
        pass

    @staticmethod
    def apply(
        mut env: DummyTestEnv,
        next: MerEnvHandler[NoneType, DummyTestEnv],
    ) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
        return next(env)


struct _TestDeriver1(Copyable, ImplicitlyCopyable, MerViewDeriver, Movable):
    def __init__(out self):
        pass

    @staticmethod
    def derive[
        Cfg: MerConfigSpec,
        ViewIdx: Int,
        E: Movable & Deinitable,
        R: HasMerRequest & Deinitable,
        inner: MerEnvHandler[E, R],
    ](mut env: R) -> Effect[MerResponse, MerError[E], R]:
        return inner(env)


struct _TestDeriver2(Copyable, ImplicitlyCopyable, MerViewDeriver, Movable):
    def __init__(out self):
        pass

    @staticmethod
    def derive[
        Cfg: MerConfigSpec,
        ViewIdx: Int,
        E: Movable & Deinitable,
        R: HasMerRequest & Deinitable,
        inner: MerEnvHandler[E, R],
    ](mut env: R) -> Effect[MerResponse, MerError[E], R]:
        return inner(env)


struct _TenantIdProvider(
    Copyable, ImplicitlyCopyable, MerSyncRequestMethodProvider, Movable
):
    comptime Value = String
    comptime REIFY: Bool = True
    comptime Env = DummyTestEnv

    def __init__(out self):
        pass

    @staticmethod
    def compute(mut env: DummyTestEnv) -> String:
        _ = env.has_request_state()
        return String("acme-corp")


struct _TestRetryPolicy(MerRetryPolicy):
    comptime Err = NoneType
    comptime ATTEMPTS: Int = 3

    @staticmethod
    def is_retryable(err: MerError[NoneType]) -> Bool:
        return err.is_sql_retryable_conflict()


struct _TestTmPolicy(MerTmPolicy):
    comptime TX_MODE: SqlTransactionMode = SqlTransactionMode.concurrent

    @staticmethod
    def activate_hook(req: MerRequest) -> Bool:
        return req.path() != String("/health")

    @staticmethod
    def commit_veto(req: MerRequest, resp: MerResponse) -> Bool:
        _ = req.path()
        return resp.status_code >= UInt16(400)


def _requires_sql[R: HasSqlClient]():
    pass


def _requires_identity[R: HasIdentity]():
    pass


def _requires_otel[R: HasOtel]():
    pass


def _requires_tracing[R: HasTracingMemory]():
    pass


def _requires_tasks[R: HasMAXTaskProvider]():
    pass


def test_minimal_commit_and_introspector() raises:
    comptime CFG = (
        Configurator()
        .add_route["hello", "/hello/{name}", ASGI_METHOD_GET]()
        .add_view[_DummyViewA, route="hello", renderer="string"]()
        .commit()
    )
    assert_equal(CFG.route_count(), 1)
    assert_equal(CFG.view_count(), 1)
    assert_equal(CFG.tween_count(), 0)
    assert_equal(CFG.deriver_count(), 0)

    comptime Intro = type_of(CFG).Introspector
    assert_equal(Intro.active_segment_count(), 5)
    assert_equal(Intro.overridden_action_count(), 0)
    var routes = Intro.routes()
    assert_equal(len(routes), 1)
    assert_equal(routes[0].name, "hello")
    assert_equal(routes[0].pattern, "/hello/{name}")
    assert_equal(routes[0].capture_count, 1)
    assert_equal(routes[0].include_path, "/")

    # Compile-time reverse URL capture check succeeds when `{name}` is supplied.
    CFG.assert_route_url["hello", PushPath[EmptyPath, "name"]]()


def test_include_route_prefix_and_outer_override() raises:
    comptime ORDERS_MOD = (
        Configurator()
        .enable_extension[MER_EXT_SQL]()
        .add_route["order_list", "/", ASGI_METHOD_GET]()
        .add_route["order_detail", "/{order_id}", ASGI_METHOD_GET]()
        .add_view[_DummyViewA, route="order_list", renderer="json"]()
        .add_view[_DummyViewB, route="order_detail", renderer="json"]()
    )
    comptime V1_GROUP = (
        Configurator()
        .add_route["health", "/health", ASGI_METHOD_GET]()
        .add_view[_DummyViewA, route="health", renderer="string"]()
    )

    # Outer app overrides included `order_list` route & view at strict-prefix includepath `()`.
    comptime APP_CFG = (
        Configurator()
        .include["orders", "/orders"](ORDERS_MOD)
        .route_prefix_context["/api/v1"](V1_GROUP)
        .add_route["order_list", "/custom-orders", ASGI_METHOD_GET]()
        .add_view[_DummyViewOverride, route="order_list", renderer="json"]()
        .commit()
    )

    comptime Intro = type_of(APP_CFG).Introspector
    assert_equal(Intro.route_count(), 3)
    assert_equal(Intro.view_count(), 3)
    assert_equal(Intro.overridden_action_count(), 2)
    assert_equal(Intro.active_segment_count(), 6)

    var routes = Intro.routes()
    assert_equal(len(routes), 3)
    assert_equal(routes[0].name, "order_detail")
    assert_equal(routes[0].pattern, "/orders/{order_id}")
    assert_equal(routes[0].include_path, "/orders")
    assert_equal(routes[1].name, "health")
    assert_equal(routes[1].pattern, "/api/v1/health")
    assert_equal(routes[1].include_path, "/")
    assert_equal(routes[2].name, "order_list")
    assert_equal(routes[2].pattern, "/custom-orders")
    assert_equal(routes[2].include_path, "/")


def test_outer_resolves_conflicting_sibling_includes() raises:
    # Two sibling includes declare the same route name; root overrides both cleanly.
    comptime SIB_A = Configurator().add_route["shared", "/a"]()
    comptime SIB_B = Configurator().add_route["shared", "/b"]()
    comptime RESOLVED = (
        Configurator()
        .include["a"](SIB_A)
        .include["b"](SIB_B)
        .add_route["shared", "/root-wins"]()
        .commit()
    )
    comptime Intro = type_of(RESOLVED).Introspector
    assert_equal(Intro.route_count(), 1)
    assert_equal(Intro.overridden_action_count(), 2)
    assert_equal(Intro.routes()[0].pattern, "/root-wins")


def test_toposort_tweens_derivers_and_renderers() raises:
    comptime CFG = (
        Configurator()
        .set_security_policy[AllowAllSecurityPolicy[NoneType, DummyTestEnv]]()
        .add_permission["view"]()
        .add_renderer["csv", _DummyCsvRenderer]()
        .override_renderer["string", "csv"]()
        .add_tween[
            "inner", _TestTween1, under=TWEEN_EXCVIEW, over=TWEEN_MAIN
        ]()
        .add_tween["outer", _TestTween2, under=TWEEN_INGRESS, over="mid"]()
        .add_tween["mid", _TestTween3, under="outer", over=TWEEN_EXCVIEW]()
        .add_view_deriver["custom_b", _TestDeriver2, under="custom_a"]()
        .add_view_deriver["custom_a", _TestDeriver1, over="custom_b"]()
        .add_route["export", "/export"]()
        .add_view[_DummyWrapperView, name="layout", renderer="html"]()
        .add_view[
            _DummyViewA,
            route="export",
            renderer="string",
            wrapper="layout",
            permission="view",
        ]()
        .commit()
    )
    assert_configured_tweens_valid[type_of(CFG), NoneType, DummyTestEnv]()

    comptime Intro = type_of(CFG).Introspector
    var tweens = Intro.sorted_tween_names()
    assert_equal(len(tweens), 3)
    assert_equal(tweens[0], "outer")
    assert_equal(tweens[1], "mid")
    assert_equal(tweens[2], "inner")
    assert_false(Intro.uses_explicit_tweens())

    var derivers = Intro.sorted_deriver_names()
    assert_equal(len(derivers), 2)
    assert_equal(derivers[0], "custom_a")
    assert_equal(derivers[1], "custom_b")

    var views = Intro.views()
    assert_equal(len(views), 2)
    # `override_renderer["string", "csv"]` redirected the export view's renderer.
    assert_equal(views[1].renderer, "csv")


def test_permissions_and_default_permission() raises:
    comptime CFG = (
        Configurator()
        .set_security_policy[AllowAllSecurityPolicy[NoneType, DummyTestEnv]]()
        .add_permission["items.read"]()
        .add_permission["items.write"]()
        .set_default_permission["items.read"]()
        .add_route["items_list", "/items", ASGI_METHOD_GET]()
        .add_route["items_edit", "/items/edit", ASGI_METHOD_GET]()
        .add_route["health", "/health", ASGI_METHOD_GET]()
        .add_view[_DummyViewA, route="items_list", renderer="string"]()
        .add_view[
            _DummyViewB,
            route="items_edit",
            renderer="string",
            permission="items.write",
        ]()
        .add_view[
            _DummyViewOverride,
            route="health",
            renderer="string",
            permission=NO_PERMISSION_REQUIRED,
        ]()
        .commit()
    )
    comptime Intro = type_of(CFG).Introspector
    assert_equal(Intro.permission_count(), 2)
    assert_equal(String(Intro.default_permission()), "items.read")
    comptime assert has_active_default_permission[type_of(CFG).ActionsType]()
    comptime assert is_registered_permission[
        type_of(CFG).ActionsType, "items.read"
    ]()
    comptime assert is_registered_permission[
        type_of(CFG).ActionsType, "items.write"
    ]()
    comptime assert is_registered_permission[
        type_of(CFG).ActionsType, NO_PERMISSION_REQUIRED
    ]()
    comptime assert not is_registered_permission[
        type_of(CFG).ActionsType, "items.delete"
    ]()


def test_explicit_tweens_override() raises:
    comptime CFG = (
        Configurator()
        .add_tween["outer", _TestTween1, under=TWEEN_INGRESS, over="inner"]()
        .add_tween["inner", _TestTween2, under="outer", over=TWEEN_EXCVIEW]()
        .set_explicit_tweens["inner, EXCVIEW, outer"]()
        .add_route["home", "/", ASGI_METHOD_GET]()
        .add_view[_DummyViewA, route="home", renderer="string"]()
        .commit()
    )
    assert_configured_tweens_valid[type_of(CFG), NoneType, DummyTestEnv]()

    comptime Intro = type_of(CFG).Introspector
    assert_true(Intro.uses_explicit_tweens())
    var effective = Intro.effective_tween_names()
    assert_equal(len(effective), 3)
    assert_equal(effective[0], "inner")
    assert_equal(effective[1], String(TWEEN_EXCVIEW))
    assert_equal(effective[2], "outer")

    var specs = sorted_tween_specs[type_of(CFG)]()
    assert_equal(len(specs), 3)
    assert_equal(specs[0].name, "inner")
    assert_equal(specs[1].name, String(TWEEN_EXCVIEW))
    assert_equal(specs[2].name, "outer")


def test_add_request_method_and_reified_slots() raises:
    comptime CFG = (
        Configurator()
        .add_request_method["tenant_id", _TenantIdProvider, reify=True]()
        .add_route["home", "/", ASGI_METHOD_GET]()
        .add_view[_DummyViewA, route="home", renderer="string"]()
        .commit()
    )
    comptime Intro = type_of(CFG).Introspector
    assert_equal(Intro.request_method_count(), 1)

    var mem = MerDummyMemory(
        control_slots=8,
        control_slot_bytes=2048,
        payload_slots=8,
        payload_slot_bytes=2048,
    )
    var env = mem.make_env()
    var computed = _TenantIdProvider.compute(env)
    assert_equal(computed, "acme-corp")

    var reified = MerReifiedMethodSlots()
    assert_equal(reified.count(), 0)
    assert_false(reified.has(StaticString("tenant_id")))

    reified.store[String](
        StaticString("tenant_id"), computed^, mem.payload_allocator()
    )
    assert_equal(reified.count(), 1)
    assert_true(reified.has(StaticString("tenant_id")))
    if case .some(ptr) = reified.get[String](StaticString("tenant_id")):
        assert_equal(ptr[], "acme-corp")
    else:
        assert_true(False)

    # Replacing an existing reified slot destroys the old value and frees its region allocation.
    reified.store[String](
        StaticString("tenant_id"), String("beta-inc"), mem.payload_allocator()
    )
    assert_equal(reified.count(), 1)
    if case .some(ptr2) = reified.get[String](StaticString("tenant_id")):
        assert_equal(ptr2[], "beta-inc")
    else:
        assert_true(False)

    reified.clear()
    assert_equal(reified.count(), 0)
    assert_false(reified.has(StaticString("tenant_id")))

    _ = reified^
    _ = env^
    assert_equal(mem.assert_zero_leaks(), 0)
    _ = mem^


def test_mer_retry_and_mer_tm_include_composition() raises:
    comptime SqlEnv = MerEnv[MER_EXT_SQL]
    comptime CFG = (
        Configurator()
        .include["retry"](mer_retry[_TestRetryPolicy, SqlEnv]())
        .include["tm"](mer_tm[_TestTmPolicy, NoneType, SqlEnv]())
        .add_route["orders", "/orders", ASGI_METHOD_GET]()
        .add_view[_DummyViewA, route="orders", renderer="string"]()
        .commit()
    )
    assert_configured_tweens_valid[type_of(CFG), NoneType, SqlEnv]()

    comptime Intro = type_of(CFG).Introspector
    assert_equal(Intro.active_segment_count(), 6)
    assert_equal(Intro.tween_count(), 2)
    var tweens = Intro.sorted_tween_names()
    assert_equal(len(tweens), 2)
    assert_equal(tweens[0], "mer.retry")
    assert_equal(tweens[1], "mer.tm")
    assert_equal(_TestTmPolicy.TX_MODE, SqlTransactionMode.concurrent)
    assert_equal(_TestRetryPolicy.ATTEMPTS, 3)


def test_conditional_mer_env_trait_conformance() raises:
    comptime MinEnv = MerEnv[MER_EXT_NONE]
    comptime assert conforms_to(MinEnv, HasMemory)
    comptime assert not conforms_to(MinEnv, HasSqlClient)
    comptime assert not conforms_to(MinEnv, HasIdentity)
    comptime assert not conforms_to(MinEnv, HasOtel)
    comptime assert not conforms_to(MinEnv, HasTracingMemory)
    comptime assert not conforms_to(MinEnv, HasMAXTaskProvider)

    comptime FullExt = (
        MER_EXT_TRACING
        | MER_EXT_OTEL
        | MER_EXT_SQL
        | MER_EXT_IDENTITY
        | MER_EXT_IDENTITY_SQL
        | MER_EXT_MAX_TASKS
    )
    comptime FullCfg = Configurator().enable_extension[FullExt]().commit()
    comptime FullEnv = FullCfg.Env
    comptime assert conforms_to(FullEnv, HasSqlClient)
    comptime assert conforms_to(FullEnv, HasIdentity)
    comptime assert conforms_to(FullEnv, HasOtel)
    comptime assert conforms_to(FullEnv, HasTracingMemory)
    comptime assert conforms_to(FullEnv, HasMAXTaskProvider)
    _requires_sql[FullEnv]()
    _requires_identity[FullEnv]()
    _requires_otel[FullEnv]()
    _requires_tracing[FullEnv]()
    _requires_tasks[FullEnv]()
    assert_equal(ext_active_segment_count(MER_EXT_NONE), 5)
    assert_equal(ext_active_segment_count(FullExt), 9)


def test_budget_proof_carve_and_zero_leak() raises:
    comptime Proof = MerBudgetProof[
        MER_EXT_NONE,
        4 * 1024 * 1024,
        CACHE_LINE_ALIGNMENT,
        1024 * 1024,
        512 * 1024,
        512 * 1024,
        256 * 1024,
        256 * 1024,
    ]
    _ = Proof()
    assert_equal(Proof.total_assigned_bytes(), 2560 * 1024)

    var slots = MerSlotLayout(
        driver_slots=16,
        driver_slot_bytes=4096,
        payload_slots=16,
        payload_slot_bytes=4096,
        cleanup_slots=8,
        cleanup_slot_bytes=2048,
        control_slots=8,
        control_slot_bytes=2048,
        cache_slots=0,
        cache_slot_bytes=0,
    )
    var plan = MerSegmentPlan(
        total_root_bytes=2 * 1024 * 1024,
        root_alignment=CACHE_LINE_ALIGNMENT,
        slots=slots,
        asgi_rust_bytes=256 * 1024,
        asgi_rust_alignment=CACHE_LINE_ALIGNMENT,
        driver_alignment=CACHE_LINE_ALIGNMENT,
        payload_alignment=CACHE_LINE_ALIGNMENT,
        cleanup_alignment=CACHE_LINE_ALIGNMENT,
        control_alignment=CACHE_LINE_ALIGNMENT,
    )
    var min_root = required_root_bytes[MER_EXT_NONE](plan)
    assert_true(min_root <= plan.total_root_bytes)

    var (segs, sealed) = carve_mer_segments[MER_EXT_NONE](plan)
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


def main() raises:
    test_minimal_commit_and_introspector()
    test_include_route_prefix_and_outer_override()
    test_outer_resolves_conflicting_sibling_includes()
    test_toposort_tweens_derivers_and_renderers()
    test_permissions_and_default_permission()
    test_explicit_tweens_override()
    test_add_request_method_and_reified_slots()
    test_mer_retry_and_mer_tm_include_composition()
    test_conditional_mer_env_trait_conformance()
    test_budget_proof_carve_and_zero_leak()
    print("test_mer_config: ALL PASSED")
