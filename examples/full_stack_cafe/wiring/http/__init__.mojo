"""HTTP body reader, header validation/forwarding, rate limiting, and `MerResponse` JSON helpers."""

from .body import enforce_cafe_rate_limit, read_cafe_body, run_with_env
from .headers import (
    BODY_MEDIA_FORM,
    BODY_MEDIA_JSON,
    BODY_MEDIA_UNSUPPORTED,
    client_rate_limit_key,
    collect_identity_headers,
    parse_body_media_type,
    scope_header_or_empty,
    secret_as_span,
)
from .responses import (
    CafeApiError,
    build_cafe_api_error_response,
    build_cafe_error_response,
    render_json_dto_response,
    send_json_bytes_with_set_cookies,
)
