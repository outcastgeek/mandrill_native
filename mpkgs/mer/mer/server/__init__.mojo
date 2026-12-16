"""Unified single-call ASGI 3.0 server package (`mer.server`) for `@mpkgs/mer`.

Exports:
- `BoundAddress` (`AsgiBoundAddress` alias so consumer `on_ready` hooks never import from `asgi`)
- `MerAppInitContext` & `MerTeardownReport`
- `MerServer` & `make_server`
- `noop_on_ready`, `noop_lifespan_hook`, `noop_configure_extensions`, `noop_init_app_state`,
  `noop_startup_effect`, `noop_shutdown_effect`, `noop_teardown_report`, `noop_fast_sync`
- `MerLocaleCatalogConfig`, `MerRateLimitConfig`, `MerServerExtensionOptions`, `serve_resolved_mer_app`
"""

from .hooks import (
    BoundAddress,
    MerAppInitContext,
    MerTeardownReport,
    noop_configure_extensions,
    noop_fast_sync,
    noop_init_app_state,
    noop_lifespan_hook,
    noop_on_ready,
    noop_on_ready_with_env,
    noop_shutdown_effect,
    noop_startup_effect,
    noop_teardown_report,
)
from .runner import (
    MerLocaleCatalogConfig,
    MerRateLimitConfig,
    MerServerExtensionOptions,
    serve_resolved_mer_app,
)
from .server import MerServer, make_server
