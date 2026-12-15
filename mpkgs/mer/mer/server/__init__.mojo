"""Unified single-call ASGI 3.0 server package (`mer.server`) for `@mpkgs/mer`.

Exports:
- `BoundAddress` (`AsgiBoundAddress` alias so consumer `on_ready` hooks never import from `asgi`)
- `MerServer` & `make_server`
- `noop_on_ready`, `noop_lifespan_hook`, `noop_configure_extensions`
- `MerLocaleCatalogConfig`, `MerRateLimitConfig`, `MerServerExtensionOptions`, `serve_resolved_mer_app`
"""

from .hooks import (
    BoundAddress,
    noop_configure_extensions,
    noop_lifespan_hook,
    noop_on_ready,
)
from .runner import (
    MerLocaleCatalogConfig,
    MerRateLimitConfig,
    MerServerExtensionOptions,
    serve_resolved_mer_app,
)
from .server import MerServer, make_server
