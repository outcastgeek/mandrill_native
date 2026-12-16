"""HTTP layer for `@mpkgs/mer` (`mer.http`): typed Pyramid-style requests, responses,
errors/RFC 9457 problems, cookies, RFC 9110 conditional validators, Server-Sent Events,
URL-encoded/multipart forms, and linear `HttpResponseHandle` commitment.
"""

from .errors import (
    HttpError,
    MER_ERR_ASGI,
    MER_ERR_BUDGET,
    MER_ERR_CONFIG,
    MER_ERR_CSRF,
    MER_ERR_DOMAIN,
    MER_ERR_FORBIDDEN,
    MER_ERR_HTTP,
    MER_ERR_MEMORY,
    MER_ERR_NOT_FOUND,
    MER_ERR_RENDERER,
    MER_ERR_TRAVERSAL,
    MER_ERR_WEB,
    MerError,
    RFC9457_DEFAULT_TYPE_URI,
    ValidationErrorEntry,
)
from .cookies import (
    MerCookie,
    SAMESITE_LAX,
    SAMESITE_NONE,
    SAMESITE_STRICT,
    SAMESITE_UNSET,
)
from .methods import (
    ANY,
    CONNECT,
    DELETE,
    GET,
    HEAD,
    Method,
    OPTIONS,
    PATCH,
    POST,
    PUT,
    TRACE,
)
from .validators import (
    check_preconditions,
    check_preconditions_raw,
    check_preconditions_scope,
    validators_from_both,
    validators_from_etag,
    validators_from_last_modified,
    validators_missing,
)
from .sse import (
    MerSseEvent,
    MerSseStream,
    mer_send_sse_event,
    read_sse_cursor_string,
)
from .multipart import (
    MerFormParams,
    MerMultipartStream,
    allocation_to_string,
    mer_complete_file_range,
    mer_cookie_flag,
    mer_cookie_many,
    mer_cookie_nonempty,
    mer_cookie_optional,
    mer_cookie_required,
    mer_header_flag,
    mer_header_many,
    mer_header_nonempty,
    mer_header_optional,
    mer_header_required,
    mer_query_flag,
    mer_query_many,
    mer_query_nonempty,
    mer_query_optional,
    mer_query_required,
    mer_send_file_range,
)
from .response import (
    MER_BODY_ALREADY_COMMITTED,
    MER_BODY_BYTES,
    MER_BODY_EMPTY,
    MER_BODY_FILE_RANGE,
    MER_BODY_TEXT,
    MER_CT_APPLICATION_JSON,
    MER_CT_OCTET_STREAM,
    MER_CT_TEXT_HTML,
    MER_CT_TEXT_PLAIN,
    MerHeader,
    MerPinnedResponseHeaders,
    MerResponse,
    MerResponseDraft,
    commit_response_to_handle,
)
from .json_writable import (
    MerJsonWritable,
    render_writable_json,
    rfc8259_max_depth_for_bytes,
)
from .url_helpers import (
    OwnedRouteParam,
    ParamKeyList,
    QueryParam,
    RouteParam,
    RouteParamSpec,
    assert_valid_route_params,
    assert_valid_route_params_with_pregenerated,
    assert_valid_static_view,
    param,
    param_pack_has_key,
    pattern_has_capture,
    qparam,
    replace_leading_locale_segment,
    resolve_url_origin,
    route_has_capture,
    url_append_elements_query_anchor,
    url_build_pattern_path_infallible,
    url_build_resource_path,
    url_is_external,
    url_is_safe_static_subpath,
    url_join_static_path,
    url_join_static_path_comptime,
    url_percent_encode_catch_all,
    url_percent_encode_fragment,
    url_percent_encode_path_segment,
    url_percent_encode_query_component,
)
from ..config import CoreEnv
from .request import (
    MerMatchEntry,
    MerRequest,
)

comptime Request = MerRequest[CoreEnv]
comptime Response = MerResponse
