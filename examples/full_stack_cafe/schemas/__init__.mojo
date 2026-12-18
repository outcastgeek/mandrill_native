"""Typed `MerJsonWritable` DTOs and `MerFormParams` / `effect.schema` request decoders for Cafe."""

from .admin import (
    AdminAccountClaimInput,
    AdminAccountItem,
    AdminAccountListResponse,
    AdminAccountRoleInput,
    AdminMutationResponse,
    AdminRoleClaimInput,
    AdminRoleDeleteInput,
    AdminRoleItem,
    AdminRoleListResponse,
    AdminRoleNameInput,
    AdminRoleRenameInput,
    extract_admin_account_claim,
    extract_admin_account_role,
    extract_admin_role_claim,
    extract_admin_role_delete,
    extract_admin_role_name,
    extract_admin_role_rename,
)
from .codec import (
    CAFE_JSON_MAX_BYTES,
    cafe_json_parse_policy,
    cafe_json_schema_policy,
    encode_writable_asgi_bytes,
    encode_writable_string,
)
from .identity_auth import (
    LoginRequest,
    LoginResponse,
    RegisterResponse,
    encode_login_response_bytes,
    parse_login_request_json,
)
from .identity_session import (
    CsrfResponse,
    LogoutResponse,
    encode_csrf_response_bytes,
    encode_logout_response_bytes,
)
from .json_fields import (
    CollectInput,
    PlaceOrderInput,
    extract_collect_input,
    extract_credentials_body,
    extract_order_id_field,
    extract_place_order_input,
)
from .orders import (
    CollectOrderResponse,
    MenuCatalogPayload,
    OrderListResponse,
    OrderRecordResponse,
    WsOrderStatusMessage,
    encode_menu_catalog_json,
    encode_ws_order_status_bytes,
)
from .pages import PageBootstrap, encode_page_bootstrap_json
