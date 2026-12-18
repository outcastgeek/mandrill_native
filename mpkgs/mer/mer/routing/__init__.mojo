"""Routing subsystem for `@mpkgs/mer` (`mer.routing`): Pyramid pattern compiler,
pure-Mojo & Phase 0A Axum `AsgiRouteTable` URL dispatch, built-in/composable route predicates,
compile-time-checked reverse URL generation (`route_path`, `route_url`, `route_path_ffi`),
and Tier-1 zero-spinlock `MerFastSyncRouter`.
"""

from .route_spec import (
    MerCompiledRoute,
    MerRouteMatchResult,
    MerRouteSegment,
    classify_capture_regex,
    effective_route_method_mask,
    format_allow_header,
    match_route_pattern,
    method_to_bit,
    method_to_bit_static,
    parse_route_pattern,
    validate_capture_value,
)
from .predicates import (
    AcceptRoutePredicate,
    AlwaysTrueRoutePredicate,
    AndRoutePredicate,
    CustomHeaderExistsPredicate,
    HeaderRoutePredicate,
    NotRoutePredicate,
    PathInfoPrefixPredicate,
    QueryParamRoutePredicate,
    RequestMethodRoutePredicate,
    RoutePredicate,
    XhrRoutePredicate,
    and_route_predicate,
    not_route_predicate,
)
from .url_dispatch import (
    MerUrlDispatcher,
    build_asgi_route_table,
    mount_asgi_table,
    route_not_allowed_error,
)
from ..http import (
    assert_valid_route_params_with_pregenerated,
    param_pack_has_key,
    pattern_has_capture,
    replace_leading_locale_segment,
    route_has_capture,
)
from .reverse_url import (
    MerBoundUrls,
    MerRoutes,
    MerUrlParam,
    UrlCaptures0,
    UrlCaptures1,
    UrlCaptures2,
    UrlCaptures3,
    UrlCaptures4,
    append_query_and_anchor,
    application_url,
    assert_valid_route_url,
    build_route_path_pure,
    current_route_path,
    current_route_url,
    percent_encode_catch_all,
    percent_encode_fragment,
    percent_encode_path_segment,
    percent_encode_query_component,
    route_path,
    route_path_ffi,
    route_url,
    routes,
)
from .fast_sync import (
    MerFastSyncRouter,
    count_fast_sync_routes,
    try_fast_sync_output_cache,
    try_fast_sync_vite_asset,
)
