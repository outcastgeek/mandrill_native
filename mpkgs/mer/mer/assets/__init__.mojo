"""Static asset serving, cache busting, compile-time Vite manifest verification (Proof #18),
and RFC 9110 `FileRangeRequest` delivery for `@mpkgs/mer` (`mer.assets`).
"""

from effect_server_web import (
    EmbeddedViteAsset,
    EmbeddedViteAssets,
    ViteAssetPolicy,
)
from .cache_buster import (
    CacheBuster,
    EmbeddedViteCacheBuster,
    ManifestCacheBuster,
    NoopCacheBuster,
    QueryStringCacheBuster,
)
from .vite_adapter import (
    ViteAssetManifest,
    ViteManifestEntry,
    serve_vite_effect,
    serve_vite_fast_sync,
    serve_vite_fast_sync_into,
    serve_vite_response,
)
from .static_view import (
    MerStaticViewSpec,
    file_range_static_response,
    is_safe_static_subpath,
    normalize_static_prefix,
    static_path,
    static_path_busted,
    static_url,
    static_url_busted,
    static_view_file_response,
)
