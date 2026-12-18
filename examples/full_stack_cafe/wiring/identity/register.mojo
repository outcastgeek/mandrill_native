"""Public account registration view (`POST /identity/register`), relying on server-configured `default_registration_roles="customer"`."""

from effect import Effect, EffectConstruction, RegionAllocator
from effect.encoding.owned import EncodingBytes
from effect_server_identity import IdentityError, RegisteredAccount, SecretBytes
from mer import MerError, MerRequest, MerResponse
from ...env import CafeEnv
from ...schemas import RegisterResponse, extract_credentials_body
from ..errors import (
    CafeError,
    mer_http_err,
    on_id_mem,
    on_mer_cafe_mem,
    register_id_err_to_mer,
)
from ..http import (
    BODY_MEDIA_JSON,
    BODY_MEDIA_UNSUPPORTED,
    client_rate_limit_key,
    enforce_cafe_rate_limit,
    parse_body_media_type,
    read_cafe_body,
    render_json_dto_response,
)


def _register_after_create(
    var username: String, var reg: RegisteredAccount, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = reg^
    return render_json_dto_response(
        RegisterResponse(True, username^, String("customer")), env, UInt16(201)
    )


def _handle_register_body(
    var media: UInt8, var body: EncodingBytes, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var ctrl_alloc: RegionAllocator
    try:
        ctrl_alloc = RegionAllocator(env.control_memory())
    except mem_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    var username: String
    var pw_for_reg: SecretBytes
    try:
        username, pw_for_reg = extract_credentials_body(
            body.as_slice(),
            media == BODY_MEDIA_JSON,
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
            ctrl_alloc,
        )
    except werr:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_web(werr)), env.memory())
    if username.byte_length() == 0 or pw_for_reg.byte_len() == 0:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](
            mer_http_err(UInt16(400), "username_and_password_required"),
            c.memory(),
        )
    var reg_eff = env.identity().register(id_c, username.copy(), pw_for_reg^)
    return reg_eff^.map_error_with_storage[
        Int, MerError[CafeError], register_id_err_to_mer
    ](c, 0).flat_map_once_with_storage[
        String, MerResponse, _register_after_create
    ](
        c, username^
    )


def register_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `POST /identity/register`."""
    guard case .some(scope) = req.scope() else:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(400), "invalid_request")
        )
    var media = parse_body_media_type(scope)
    if media == BODY_MEDIA_UNSUPPORTED:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(415), "unsupported_media_type")
        )
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = req.effect_construction[CafeError, CafeEnv]()
    except mem_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    var body_eff = read_cafe_body(req).flat_map_once_with_storage[
        UInt8, MerResponse, _handle_register_body
    ](c, media)
    return enforce_cafe_rate_limit(
        req, client_rate_limit_key(scope, "register"), body_eff^
    )
