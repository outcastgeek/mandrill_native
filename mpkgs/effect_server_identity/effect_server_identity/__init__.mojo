"""Mojo 1.3 `effect_server_identity` package over untouched `crates/effect_server_identity`.

Provides bounded-memory regional Identity workflows inside consumer's dedicated
`Region[IdentitySegment]`, compile-time policy/capability gates (`IdentityHandle[Caps, Policies]`),
affine single-use `RecentSelfGrant`s, volatile-zeroing move-only `SecretBytes`, shared
`effect_sql.SqlKernel` persistence, and `IdentityAsgiHook` projection via `EXT_IDENTITY_GRANT`.
"""

from .asgi import (
    IdentityAsgiHook,
    ProtectedRouteRule,
    install_identity_hook,
    read_scope_identity_grant,
)
from .capabilities import HasIdentity, HasIdentityMemory
from .config import (
    CAP_ADMIN,
    CAP_ALL,
    CAP_CONSENT,
    CAP_CONTACT,
    CAP_EXTERNAL,
    CAP_KEYRING,
    CAP_PASSWORD,
    CAP_REQUESTS,
    CAP_SESSIONS,
    CAP_SNAPSHOTS,
    COOKIE_SAMESITE_LAX,
    COOKIE_SAMESITE_NONE,
    COOKIE_SAMESITE_STRICT,
    DURABLE_REQUEST_DELIVERY,
    DURABLE_REQUEST_NOTIFICATION,
    DURABLE_REQUEST_PERSONAL_DATA_JOB,
    IDENTITY_SCOPE_HEADER_BYTES,
    PERM_OP_ACCOUNTS_READ,
    PERM_OP_ACCOUNT_MUTATION,
    PERM_OP_APPLICATION,
    PERM_OP_MEMBERSHIP_ADD,
    PERM_OP_MEMBERSHIP_REMOVE,
    PERM_OP_ROLES_READ,
    PERM_OP_ROLE_CLAIM_ADD,
    PERM_OP_ROLE_CLAIM_REMOVE,
    PERM_OP_ROLE_CREATE,
    PERM_OP_ROLE_DELETE,
    PERM_OP_ROLE_RENAME,
    PERM_TARGET_ACCOUNT,
    PERM_TARGET_ACCOUNTS,
    PERM_TARGET_APPLICATION,
    PERM_TARGET_ROLE,
    PERM_TARGET_ROLES,
    POL_ALL,
    POL_BEARER,
    POL_BROWSER_CSRF,
    POL_COOKIES,
    POL_MFA,
    POL_PASSKEYS,
    CookiePolicy,
    GrantPolicy,
    IdentityCapacity,
    IdentitySegmentBudget,
    IdentityServiceConfig,
    PasswordCryptoConfig,
    StaticGrantPolicy,
)
from .demand import IdentityDemand, query_identity_demand
from .errors import IdentityError
from .ffi import assert_identity_c_abi_layouts
from .grants import (
    AccountSummary,
    AntiforgeryBundle,
    BearerTokens,
    CompletedLogin,
    CookieAuthResult,
    CookieSignInResult,
    EnrollmentGrant,
    LoginResult,
    PageListing,
    PendingLoginGrant,
    PermissionGrant,
    PreferenceDocument,
    ProtectedRequestGrant,
    RecentSelfGrant,
    RegisteredAccount,
    RoleGrant,
    RoleView,
    ScopeGrant,
    ScopeIdentityGrant,
    SelfGrant,
    SplitGrants,
    StoredSessionResult,
    Uuid16,
    VerifiedExternalGrant,
)
from .handle import HttpHeader, IdentityHandle
from .memory import IdentityMemorySnapshot, IdentityPartitionUsage
from .secret import SecretBytes
from .sql import identity_migration_step, open_sqlx_identity_from_client
