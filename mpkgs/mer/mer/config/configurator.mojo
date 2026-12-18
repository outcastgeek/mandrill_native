"""Compile-time Pyramid configuration trait (`MerConfigSpec`), `AppState` merger, and
4-phase commit validator (`validate_committed_config`).

The single canonical user-facing `Configurator` and `CommittedConfigurator` live in
`mer.configurator` (re-exported at `mer.Configurator` / `mer.CommittedConfigurator`),
eliminating any duplicate configurator split while keeping `mer.config` acyclic.
"""

from effect_server_identity import CAP_ALL, POL_ALL
from .actions import ActionEmpty, ActionList
from .conflicts import assert_no_conflicts
from .extensions import MER_EXT_NONE, validate_extension_dependencies
from .introspector import (
    all_active_fast_sync_views_valid,
    all_active_permissions_have_policy,
    all_active_permissions_registered,
    all_active_routes_valid,
    all_active_views_have_valid_renderers,
    all_active_views_have_valid_routes,
    all_active_views_have_valid_wrappers,
)
from .toposort import (
    assert_valid_derivers,
    assert_valid_explicit_tweens,
    assert_valid_tweens,
)


trait MerConfigSpec:
    """Structural compile-time configuration interface satisfied by `Configurator` and
    `CommittedConfigurator`.
    """

    comptime ActionsType: ActionList
    comptime ExtensionsMask: UInt32
    comptime IdentityCapsMask: UInt32
    comptime IdentityPoliciesMask: UInt32
    comptime TaskWidthValue: Int
    comptime AppStateType: Movable & Deinitable


struct EmptyMerConfigSpec(Copyable, ImplicitlyCopyable, MerConfigSpec, Movable):
    """Minimal zero-action `MerConfigSpec` marker used as a type-parameter default in leaf
    packages (e.g. `mer.i18n.dsl`) without importing `mer.configurator`.
    """

    comptime ActionsType = ActionEmpty
    comptime ExtensionsMask: UInt32 = MER_EXT_NONE
    comptime IdentityCapsMask: UInt32 = CAP_ALL
    comptime IdentityPoliciesMask: UInt32 = POL_ALL
    comptime TaskWidthValue: Int = 4
    comptime AppStateType = NoneType


comptime MergedAppState[
    Left: Movable & Deinitable,
    Right: Movable & Deinitable,
]: Movable & Deinitable = (Right if Left == NoneType else Left)


def validate_committed_config[Actions: ActionList, Extensions: UInt32]():
    """Run all 4 Pyramid compile-time commit phases; fail fast with exact `comptime assert` diagnostics.

    Enforces:
    - Phase 0: Extension dependency graph (`MER_EXT_IDENTITY_SQL` -> `MER_EXT_SQL`, etc.)
    - Conflict resolution across all phases (strict-prefix outer `includepath` wins, including
      `add_permission`, `set_default_permission`, `set_explicit_tweens`, `add_request_method`)
    - Phase 1: Implicit tween topo-sort, explicit tween validation (#55), view deriver topo-sort (#59)
    - Phase 2: Route & static-view pattern syntax and unique capture names
    - Phase 3: View route/renderer/wrapper cross-references, `SecurityPolicy` presence for all
      views, WebSocket views (#58), and `set_default_permission` (#52), and registered permission
      guard (#53).
    """
    # Phase 0: Extension graph consistency.
    validate_extension_dependencies[Extensions]()

    # Conflict resolution across all phases (outer strict-prefix includepath wins).
    assert_no_conflicts[Actions]()

    # Phase 1: Topological ordering of tweens, explicit tweens validation, and view derivers.
    assert_valid_tweens[Actions]()
    assert_valid_explicit_tweens[Actions]()
    assert_valid_derivers[Actions]()

    # Phase 2: Route and static-view pattern syntax & unique capture names.
    comptime assert all_active_routes_valid[Actions](), (
        "ConfigurationError: invalid route pattern syntax, non-terminal"
        " wildcard, or duplicate capture name"
    )

    # Phase 3: Cross-reference integrity for views, renderers, wrappers, and permissions.
    comptime assert all_active_views_have_valid_routes[Actions](), (
        "ConfigurationError: add_view / add_websocket_view references an"
        " unregistered route name"
    )
    comptime assert all_active_views_have_valid_renderers[Actions](), (
        "ConfigurationError: view or override_renderer references an"
        " unregistered renderer name"
    )
    comptime assert all_active_views_have_valid_wrappers[Actions](), (
        "ConfigurationError: add_view `wrapper=` references an unregistered"
        " wrapper view name"
    )
    comptime assert all_active_permissions_have_policy[Actions](), (
        "ConfigurationError: add_view, add_websocket_view, or"
        " set_default_permission declares a permission without a configured"
        " SecurityPolicy"
    )
    comptime assert all_active_permissions_registered[Actions](), (
        "ConfigurationError: permission referenced in view, websocket view, or"
        " set_default_permission is not registered via"
        " Configurator.add_permission[...]"
    )
    comptime assert all_active_fast_sync_views_valid[Actions](), (
        "ConfigurationError: fast_sync=True route or view cannot combine with"
        " permission, require_csrf, wrapper, decorator, or http_cache"
    )
