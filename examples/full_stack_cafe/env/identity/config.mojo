"""Identity Data Protection keyring, trusted origin builder, `AdminPolicyMap`, and `IdentityServiceConfig`."""

from effect_server_identity import (
    AdminPolicyMap,
    COOKIE_SAMESITE_LAX,
    CookiePolicy,
    IdentityServiceConfig,
    PERM_OP_ACCOUNTS_READ,
    PERM_OP_ACCOUNT_MUTATION,
    PERM_OP_MEMBERSHIP_ADD,
    PERM_OP_MEMBERSHIP_REMOVE,
    PERM_OP_ROLES_READ,
    PERM_OP_ROLE_CLAIM_ADD,
    PERM_OP_ROLE_CLAIM_REMOVE,
    PERM_OP_ROLE_CREATE,
    PERM_OP_ROLE_DELETE,
    PERM_OP_ROLE_RENAME,
    PasswordCryptoConfig,
)
from ...budget import CAFE_GRANT_POLICY


comptime CAFE_KEYRING_XML: StaticString = (
    '<repository><key id="77777777-7777-4777-8777-777777777777"'
    ' version="1"><creationDate>2025-01-01T00:00:00Z</creationDate><activationDate>2025-01-01T00:00:00Z</activationDate><expirationDate>2099-12-31T00:00:00Z</expirationDate><descriptor'
    ' deserializerType="Microsoft.AspNetCore.DataProtection.AuthenticatedEncryption.ConfigurationModel.AuthenticatedEncryptorDescriptorDeserializer,'
    ' Microsoft.AspNetCore.DataProtection"><descriptor><encryption'
    ' algorithm="AES_256_CBC" /><validation algorithm="HMACSHA256" /><masterKey'
    ' xmlns:p4="http://schemas.asp.net/2015/03/dataProtection"'
    ' p4:requiresEncryption="true"><value>MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=</value></masterKey></descriptor></descriptor></key></repository>'
)

comptime CAFE_TRUSTED_ORIGIN: StaticString = "https://cafe.local"
comptime CAFE_SEED_OPERATOR_USER: StaticString = "cafe_operator"
comptime CAFE_SEED_OPERATOR_PASS: StaticString = "CafeOperator-2026!"


def build_cafe_trusted_origins(host: String, port: Int) -> String:
    """Build same-scheme CSV of trusted origins for `BrowserSecurityPolicy`.

    `BrowserSecurityPolicy` forbids mixing `http://` and `https://` in one policy.
    For local HTTP listeners (`port > 0`), trust both `http://127.0.0.1:<port>` and
    `http://localhost:<port>` so real browsers can sign in and submit CSRF forms cleanly.
    """
    if port > 0:
        var p = String(port)
        var out = String("http://127.0.0.1:") + p + ",http://localhost:" + p
        if (
            host != "127.0.0.1"
            and host != "localhost"
            and len(host.as_bytes()) > 0
        ):
            out += ",http://" + host + ":" + p
        return out^
    return String(CAFE_TRUSTED_ORIGIN)


def build_cafe_admin_policies() -> AdminPolicyMap:
    """Configure live DB fail-closed admin RBAC policies with step-up `RecentSelfGrant` on role mutations."""
    var policies = AdminPolicyMap()
    policies.require_role(
        PERM_OP_ACCOUNTS_READ, String("operator"), require_recent=False
    )
    policies.require_role(
        PERM_OP_ACCOUNT_MUTATION, String("operator"), require_recent=False
    )
    policies.require_role(
        PERM_OP_MEMBERSHIP_ADD, String("operator"), require_recent=False
    )
    policies.require_role(
        PERM_OP_MEMBERSHIP_REMOVE, String("operator"), require_recent=False
    )
    policies.require_role(
        PERM_OP_ROLES_READ, String("operator"), require_recent=False
    )
    policies.require_role(
        PERM_OP_ROLE_CREATE, String("operator"), require_recent=True
    )
    policies.require_role(
        PERM_OP_ROLE_RENAME, String("operator"), require_recent=True
    )
    policies.require_role(
        PERM_OP_ROLE_DELETE, String("operator"), require_recent=True
    )
    policies.require_role(
        PERM_OP_ROLE_CLAIM_ADD, String("operator"), require_recent=False
    )
    policies.require_role(
        PERM_OP_ROLE_CLAIM_REMOVE, String("operator"), require_recent=False
    )
    return policies^


def build_cafe_identity_config(
    host: String = String("127.0.0.1"), port: Int = 8080
) -> IdentityServiceConfig:
    var gp = CAFE_GRANT_POLICY().to_grant_policy()
    var cp = CookiePolicy(
        cookie_name=String(".Cafe.Auth"),
        cookie_path=String("/"),
        same_site=COOKIE_SAMESITE_LAX,
        secure=False,
        http_only=True,
        allow_refresh=True,
        session_lifetime_secs=UInt64(3600),
        cookie_header_limit_bytes=16384,
    )
    return IdentityServiceConfig(
        grant_policy=gp,
        cookie_policy=cp^,
        password_crypto=PasswordCryptoConfig(UInt32(5000)),
        bearer_lifetime_secs=UInt64(1800),
        bearer_header_limit_bytes=16384,
        auth_scheme=String("Cafe.Auth"),
        trusted_origin=build_cafe_trusted_origins(host, port),
        initial_keyring_xml=String(CAFE_KEYRING_XML),
        passkey_rp_id=String("cafe.local"),
        passkey_rp_name=String("Full Stack Cafe"),
        passkey_origin=String(CAFE_TRUSTED_ORIGIN),
        external_shared_secret=String("full-stack-cafe-ext-secret"),
        key_repo_owner=String("full-stack-cafe-host"),
        default_registration_roles=String("customer"),
        admin_policies=build_cafe_admin_policies(),
    )
