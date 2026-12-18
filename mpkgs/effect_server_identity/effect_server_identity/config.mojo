"""Consumer-owned Identity capacities, segment budgets, static grant policies, and bitmasks.

ZERO library-chosen default memory budgets: every capacity and partition byte floor must be
explicitly supplied by the consumer and validated against `query_identity_demand(...)`.
"""

from effect.core.capture import UnsafeAuditedCapture

# Policy bitmasks enforced at compile time on `IdentityHandle[Caps, Policies]`
comptime POL_COOKIES = UInt32(1) << UInt32(0)
comptime POL_BEARER = UInt32(1) << UInt32(1)
comptime POL_PASSKEYS = UInt32(1) << UInt32(2)
comptime POL_BROWSER_CSRF = UInt32(1) << UInt32(3)
comptime POL_MFA = UInt32(1) << UInt32(4)
comptime POL_ALL = (
    POL_COOKIES | POL_BEARER | POL_PASSKEYS | POL_BROWSER_CSRF | POL_MFA
)

# Capability bitmasks enforced at compile time on `IdentityHandle[Caps, Policies]`
comptime CAP_PASSWORD = UInt32(1) << UInt32(0)
comptime CAP_ADMIN = UInt32(1) << UInt32(1)
comptime CAP_EXTERNAL = UInt32(1) << UInt32(2)
comptime CAP_SESSIONS = UInt32(1) << UInt32(3)
comptime CAP_CONSENT = UInt32(1) << UInt32(4)
comptime CAP_KEYRING = UInt32(1) << UInt32(5)
comptime CAP_CONTACT = UInt32(1) << UInt32(6)
comptime CAP_SNAPSHOTS = UInt32(1) << UInt32(7)
comptime CAP_REQUESTS = UInt32(1) << UInt32(8)
comptime CAP_ALL = (
    CAP_PASSWORD
    | CAP_ADMIN
    | CAP_EXTERNAL
    | CAP_SESSIONS
    | CAP_CONSENT
    | CAP_KEYRING
    | CAP_CONTACT
    | CAP_SNAPSHOTS
    | CAP_REQUESTS
)

# Cookie SameSite discriminants
comptime COOKIE_SAMESITE_STRICT = UInt8(0)
comptime COOKIE_SAMESITE_LAX = UInt8(1)
comptime COOKIE_SAMESITE_NONE = UInt8(2)

# Permission target kinds matching `rust/src/abi.rs`
comptime PERM_TARGET_ACCOUNT = UInt8(0)
comptime PERM_TARGET_ROLE = UInt8(1)
comptime PERM_TARGET_ACCOUNTS = UInt8(2)
comptime PERM_TARGET_ROLES = UInt8(3)
comptime PERM_TARGET_APPLICATION = UInt8(4)

# Permission operation kinds matching `rust/src/abi.rs`
comptime PERM_OP_ACCOUNTS_READ = UInt8(0)
comptime PERM_OP_ACCOUNT_MUTATION = UInt8(1)
comptime PERM_OP_MEMBERSHIP_ADD = UInt8(2)
comptime PERM_OP_MEMBERSHIP_REMOVE = UInt8(3)
comptime PERM_OP_ROLES_READ = UInt8(4)
comptime PERM_OP_ROLE_CREATE = UInt8(5)
comptime PERM_OP_ROLE_RENAME = UInt8(6)
comptime PERM_OP_ROLE_DELETE = UInt8(7)
comptime PERM_OP_ROLE_CLAIM_ADD = UInt8(8)
comptime PERM_OP_ROLE_CLAIM_REMOVE = UInt8(9)
comptime PERM_OP_APPLICATION = UInt8(10)

# Durable request kinds
comptime DURABLE_REQUEST_DELIVERY = UInt8(0)
comptime DURABLE_REQUEST_NOTIFICATION = UInt8(1)
comptime DURABLE_REQUEST_PERSONAL_DATA_JOB = UInt8(2)

# `RoleClaimAuthorizationPolicy` requirement discriminants matching `rust/src/abi.rs`
comptime AUTH_REQ_AUTHENTICATED = UInt8(0)
comptime AUTH_REQ_ROLE = UInt8(1)
comptime AUTH_REQ_CLAIM = UInt8(2)
comptime AUTH_REQ_CLAIM_TYPE = UInt8(3)
comptime AUTH_REQ_PERMISSION = UInt8(4)
comptime AUTH_REQ_ROUTE_PERMISSION = UInt8(5)

# Authoritative fixed binary header size preceding `username || roles_csv || perms_csv`
# in the `EXT_IDENTITY_GRANT` ASGI scope payload (`rust/src/grants.rs::SCOPE_HEADER_BYTES`).
comptime IDENTITY_SCOPE_HEADER_BYTES = 32


enum AuthOutcome(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Native Mojo 1.3.0 authentication workflow outcome discriminant."""

    case completed
    case pending
    case rejected
    case missing

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def _discriminant(self) -> UInt8:
        match self:
            case .completed:
                return UInt8(0)
            case .pending:
                return UInt8(1)
            case .rejected:
                return UInt8(2)
            case .missing:
                return UInt8(3)

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self._discriminant() == other._discriminant()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .completed:
                writer.write("AuthOutcome.completed")
            case .pending:
                writer.write("AuthOutcome.pending")
            case .rejected:
                writer.write("AuthOutcome.rejected")
            case .missing:
                writer.write("AuthOutcome.missing")


enum GrantKind(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Native Mojo 1.3.0 taxonomy of opaque Rust `GrantTable` grant handles."""

    case self_grant
    case recent_self
    case protected_request
    case pending_login
    case enrollment
    case verified_external
    case permission
    case scope
    case role
    case completed_login
    case bootstrap

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def _discriminant(self) -> UInt8:
        match self:
            case .self_grant:
                return UInt8(0)
            case .recent_self:
                return UInt8(1)
            case .protected_request:
                return UInt8(2)
            case .pending_login:
                return UInt8(3)
            case .enrollment:
                return UInt8(4)
            case .verified_external:
                return UInt8(5)
            case .permission:
                return UInt8(6)
            case .scope:
                return UInt8(7)
            case .role:
                return UInt8(8)
            case .completed_login:
                return UInt8(9)
            case .bootstrap:
                return UInt8(10)

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self._discriminant() == other._discriminant()

    def write_to(self, mut writer: Some[Writer]):
        writer.write("GrantKind(", Int(self._discriminant()), ")")


enum CookieSameSiteKind(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Native Mojo 1.3.0 HTTP cookie `SameSite` policy."""

    case strict
    case lax
    case none

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def to_u8(self) -> UInt8:
        match self:
            case .strict:
                return COOKIE_SAMESITE_STRICT
            case .lax:
                return COOKIE_SAMESITE_LAX
            case .none:
                return COOKIE_SAMESITE_NONE

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self.to_u8() == other.to_u8()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .strict:
                writer.write("Strict")
            case .lax:
                writer.write("Lax")
            case .none:
                writer.write("None")


struct AuthRequirement(Copyable, Movable, UnsafeAuditedCapture):
    """One conjunctive requirement compiled onto untouched `RoleClaimAuthorizationPolicy`.
    """

    var kind: UInt8
    var primary: String
    var secondary: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        kind: UInt8,
        var primary: String = String(""),
        var secondary: String = String(""),
    ):
        self.kind = kind
        self.primary = primary^
        self.secondary = secondary^

    def __init__(out self, *, copy: Self):
        self.kind = copy.kind
        self.primary = copy.primary.copy()
        self.secondary = copy.secondary.copy()

    @staticmethod
    def authenticated() -> Self:
        """Require an authenticated principal (`RoleClaimAuthorizationPolicy::require_authenticated_user`).
        """
        return Self(AUTH_REQ_AUTHENTICATED)

    @staticmethod
    def role(var role_name: String) -> Self:
        """Require an authenticated principal carrying `role_name` (`require_role`).
        """
        return Self(AUTH_REQ_ROLE, role_name^)

    @staticmethod
    def claim(var claim_type: String, var claim_value: String) -> Self:
        """Require an exact `(claim_type, claim_value)` claim match (`require_claim`).
        """
        return Self(AUTH_REQ_CLAIM, claim_type^, claim_value^)

    @staticmethod
    def claim_type(var claim_type: String) -> Self:
        """Require presence of `claim_type` with any value (`require_claim_type`).
        """
        return Self(AUTH_REQ_CLAIM_TYPE, claim_type^)

    @staticmethod
    def permission(
        var permission_value: String, var claim_type: String = String("")
    ) -> Self:
        """Require `permission_value` under default `"permission"` or custom `claim_type`.
        """
        return Self(AUTH_REQ_PERMISSION, permission_value^, claim_type^)

    @staticmethod
    def route_permission(var method: String, var route: String) -> Self:
        """Require exact normalized `"{METHOD} {route}"` permission (`require_route_permission`).
        """
        return Self(AUTH_REQ_ROUTE_PERMISSION, method^, route^)


struct AdminPolicyRule(Copyable, Movable, UnsafeAuditedCapture):
    """Server-configured live DB authorization requirement for one `PERM_OP_*` operation.

    Admin operations `PERM_OP_ACCOUNTS_READ`..`PERM_OP_ROLE_CLAIM_REMOVE` are strictly
    fail-closed unless explicitly granted by a configured `AdminPolicyRule` evaluated
    against live DB roles + `effect_identity_role_claims` + user claims!
    """

    var op_kind: UInt8
    var req_kind: UInt8
    var require_recent: Bool
    var primary: String
    var secondary: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        op_kind: UInt8,
        req_kind: UInt8,
        require_recent: Bool = False,
        var primary: String = String(""),
        var secondary: String = String(""),
    ):
        self.op_kind = op_kind
        self.req_kind = req_kind
        self.require_recent = require_recent
        self.primary = primary^
        self.secondary = secondary^

    def __init__(out self, *, copy: Self):
        self.op_kind = copy.op_kind
        self.req_kind = copy.req_kind
        self.require_recent = copy.require_recent
        self.primary = copy.primary.copy()
        self.secondary = copy.secondary.copy()

    @staticmethod
    def require_role(
        op_kind: UInt8,
        var role: String,
        require_recent: Bool = False,
    ) -> Self:
        return Self(op_kind, AUTH_REQ_ROLE, require_recent, role^)

    @staticmethod
    def require_permission(
        op_kind: UInt8,
        var permission: String,
        require_recent: Bool = False,
        var claim_type: String = String(""),
    ) -> Self:
        return Self(
            op_kind, AUTH_REQ_PERMISSION, require_recent, permission^, claim_type^
        )

    @staticmethod
    def require_claim(
        op_kind: UInt8,
        var claim_type: String,
        var claim_value: String,
        require_recent: Bool = False,
    ) -> Self:
        return Self(
            op_kind, AUTH_REQ_CLAIM, require_recent, claim_type^, claim_value^
        )

    @staticmethod
    def require_authenticated(
        op_kind: UInt8,
        require_recent: Bool = False,
    ) -> Self:
        return Self(op_kind, AUTH_REQ_AUTHENTICATED, require_recent)


struct AdminPolicyMap(Copyable, Movable, UnsafeAuditedCapture):
    """Per-operation admin authorization ruleset (empty = fail-closed on all admin ops)."""

    var rules: List[AdminPolicyRule]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        self.rules = List[AdminPolicyRule]()

    def __init__(out self, var rules: List[AdminPolicyRule]):
        self.rules = rules^

    def __init__(out self, *, copy: Self):
        self.rules = copy.rules.copy()

    def add(mut self, var rule: AdminPolicyRule):
        self.rules.append(rule^)

    def require_role(
        mut self,
        op_kind: UInt8,
        var role: String,
        require_recent: Bool = False,
    ):
        self.rules.append(
            AdminPolicyRule.require_role(op_kind, role^, require_recent)
        )

    def require_permission(
        mut self,
        op_kind: UInt8,
        var permission: String,
        require_recent: Bool = False,
        var claim_type: String = String(""),
    ):
        self.rules.append(
            AdminPolicyRule.require_permission(
                op_kind, permission^, require_recent, claim_type^
            )
        )

    def require_role_for_all_admin_ops(
        mut self,
        role: String,
        require_recent: Bool = False,
    ):
        """Require `role` (and optional `RecentSelfGrant`) across all 10 admin RBAC operations.
        """
        self.require_role(PERM_OP_ACCOUNTS_READ, role.copy(), require_recent)
        self.require_role(PERM_OP_ACCOUNT_MUTATION, role.copy(), require_recent)
        self.require_role(PERM_OP_MEMBERSHIP_ADD, role.copy(), require_recent)
        self.require_role(PERM_OP_MEMBERSHIP_REMOVE, role.copy(), require_recent)
        self.require_role(PERM_OP_ROLES_READ, role.copy(), require_recent)
        self.require_role(PERM_OP_ROLE_CREATE, role.copy(), require_recent)
        self.require_role(PERM_OP_ROLE_RENAME, role.copy(), require_recent)
        self.require_role(PERM_OP_ROLE_DELETE, role.copy(), require_recent)
        self.require_role(PERM_OP_ROLE_CLAIM_ADD, role.copy(), require_recent)
        self.require_role(PERM_OP_ROLE_CLAIM_REMOVE, role.copy(), require_recent)


struct BootstrapRoleClaim(Copyable, Movable, UnsafeAuditedCapture):
    """One `(role_name, claim_type, claim_value)` entry seeded by `BootstrapPlan`."""

    var role_name: String
    var claim_type: String
    var claim_value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var role_name: String,
        var claim_type: String,
        var claim_value: String,
    ):
        self.role_name = role_name^
        self.claim_type = claim_type^
        self.claim_value = claim_value^

    def __init__(out self, *, copy: Self):
        self.role_name = copy.role_name.copy()
        self.claim_type = copy.claim_type.copy()
        self.claim_value = copy.claim_value.copy()


struct BootstrapAccount(Copyable, Movable, UnsafeAuditedCapture):
    """One initial account + comma-separated role list seeded by `BootstrapPlan`."""

    var username: String
    var password: String
    var roles_csv: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var username: String,
        var password: String,
        var roles_csv: String,
    ):
        self.username = username^
        self.password = password^
        self.roles_csv = roles_csv^

    def __init__(out self, *, copy: Self):
        self.username = copy.username.copy()
        self.password = copy.password.copy()
        self.roles_csv = copy.roles_csv.copy()


struct BootstrapPlan(Copyable, Movable, UnsafeAuditedCapture):
    """Idempotent startup RBAC seed plan executed once via linear `IdentityBootstrapHandle`.
    """

    var roles: List[String]
    var role_claims: List[BootstrapRoleClaim]
    var accounts: List[BootstrapAccount]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        self.roles = List[String]()
        self.role_claims = List[BootstrapRoleClaim]()
        self.accounts = List[BootstrapAccount]()

    def __init__(out self, *, copy: Self):
        self.roles = copy.roles.copy()
        self.role_claims = copy.role_claims.copy()
        self.accounts = copy.accounts.copy()

    def add_role(mut self, var role_name: String):
        self.roles.append(role_name^)

    def add_role_permission(
        mut self, var role_name: String, var permission: String
    ):
        self.role_claims.append(
            BootstrapRoleClaim(role_name^, String("permission"), permission^)
        )

    def add_role_claim(
        mut self,
        var role_name: String,
        var claim_type: String,
        var claim_value: String,
    ):
        self.role_claims.append(
            BootstrapRoleClaim(role_name^, claim_type^, claim_value^)
        )

    def add_account(
        mut self,
        var username: String,
        var password: String,
        var roles_csv: String,
    ):
        self.accounts.append(BootstrapAccount(username^, password^, roles_csv^))


@fieldwise_init
struct IdentityCapacity(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Explicit consumer-supplied workload capacities (no hidden library defaults).

    Enforces `password_workers <= max_blocking_threads` so password hashing never
    starves the shared Tokio blocking pool or regular authenticated requests.
    Every count and byte ceiling is required explicitly (`scope_payload_bytes >= 32`,
    `result_text_bytes > 0`, `grants_per_admitted_lane > 0`).
    """

    var workflow_admission: UInt32
    var password_workers: UInt32
    var password_managers: UInt32
    var max_blocking_threads: UInt32
    var invocations: UInt32
    var security_records_per_invocation: UInt32
    var security_record_bytes: UInt32
    var record_operations: UInt32
    var record_bytes: UInt32
    var challenge_capacity: UInt32
    var scope_payload_bytes: UInt32
    var result_text_bytes: UInt32
    var grants_per_admitted_lane: UInt32

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


def validate_identity_capacities(c: IdentityCapacity) -> Bool:
    """Validate consumer-supplied `IdentityCapacity` bounds without clamping or defaults.
    """
    if (
        c.workflow_admission == UInt32(0)
        or c.password_workers == UInt32(0)
        or c.password_managers == UInt32(0)
        or c.invocations == UInt32(0)
        or c.security_records_per_invocation == UInt32(0)
        or c.security_record_bytes == UInt32(0)
        or c.record_operations == UInt32(0)
        or c.record_bytes == UInt32(0)
        or c.challenge_capacity == UInt32(0)
        or c.scope_payload_bytes < UInt32(IDENTITY_SCOPE_HEADER_BYTES)
        or c.result_text_bytes == UInt32(0)
        or c.grants_per_admitted_lane == UInt32(0)
    ):
        return False
    if (
        c.max_blocking_threads > UInt32(0)
        and c.password_workers > c.max_blocking_threads
    ):
        return False
    return True


@fieldwise_init
struct IdentitySegmentBudget(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Consumer-chosen byte ceilings for all 6 disjoint partitions inside `Region[IdentitySegment]`.
    """

    var total_segment_bytes: Int
    var alignment: Int
    var meta_bytes: Int
    var admission_bytes: Int
    var crypto_bytes: Int
    var invocations_bytes: Int
    var security_records_bytes: Int
    var records_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct GrantPolicy(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Runtime grant lifetimes validated by `crates/effect_server_identity`."""

    var self_lifetime_secs: Int64
    var recent_lifetime_secs: Int64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


struct StaticGrantPolicy[SelfLifetimeSecs: Int64, RecentLifetimeSecs: Int64](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Compile-time checked grant policy guaranteeing `0 < RecentLifetimeSecs <= SelfLifetimeSecs`.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert (
            Self.SelfLifetimeSecs > 0
        ), "StaticGrantPolicy: SelfLifetimeSecs must be > 0"
        comptime assert (
            Self.RecentLifetimeSecs > 0
        ), "StaticGrantPolicy: RecentLifetimeSecs must be > 0"
        comptime assert (
            Self.RecentLifetimeSecs <= Self.SelfLifetimeSecs
        ), "StaticGrantPolicy: RecentLifetimeSecs must be <= SelfLifetimeSecs"

    def to_grant_policy(self) -> GrantPolicy:
        comptime assert (
            Self.SelfLifetimeSecs > 0
        ), "StaticGrantPolicy: SelfLifetimeSecs must be > 0"
        comptime assert (
            Self.RecentLifetimeSecs > 0
        ), "StaticGrantPolicy: RecentLifetimeSecs must be > 0"
        comptime assert (
            Self.RecentLifetimeSecs <= Self.SelfLifetimeSecs
        ), "StaticGrantPolicy: RecentLifetimeSecs must be <= SelfLifetimeSecs"
        return GrantPolicy(Self.SelfLifetimeSecs, Self.RecentLifetimeSecs)


@fieldwise_init
struct CookiePolicy(Copyable, Movable, UnsafeAuditedCapture):
    """Explicit cookie session and browser-context path configuration."""

    var cookie_name: String
    var cookie_path: String
    var same_site: UInt8
    var secure: Bool
    var http_only: Bool
    var allow_refresh: Bool
    var session_lifetime_secs: UInt64
    var cookie_header_limit_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, *, copy: Self):
        self.cookie_name = copy.cookie_name.copy()
        self.cookie_path = copy.cookie_path.copy()
        self.same_site = copy.same_site
        self.secure = copy.secure
        self.http_only = copy.http_only
        self.allow_refresh = copy.allow_refresh
        self.session_lifetime_secs = copy.session_lifetime_secs
        self.cookie_header_limit_bytes = copy.cookie_header_limit_bytes


@fieldwise_init
struct PasswordCryptoConfig(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Explicit password hashing configuration."""

    var iterations: UInt32

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


struct IdentityServiceConfig(Copyable, Movable, UnsafeAuditedCapture):
    """Complete explicit Identity service configuration supplied by the consumer.
    """

    var grant_policy: GrantPolicy
    var cookie_policy: CookiePolicy
    var password_crypto: PasswordCryptoConfig
    var bearer_lifetime_secs: UInt64
    var bearer_header_limit_bytes: Int
    var auth_scheme: String
    var trusted_origin: String
    var initial_keyring_xml: String
    var passkey_rp_id: String
    var passkey_rp_name: String
    var passkey_origin: String
    var external_shared_secret: String
    var key_repo_owner: String
    var default_registration_roles: String
    var admin_policies: AdminPolicyMap

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        grant_policy: GrantPolicy,
        var cookie_policy: CookiePolicy,
        password_crypto: PasswordCryptoConfig,
        bearer_lifetime_secs: UInt64,
        bearer_header_limit_bytes: Int,
        var auth_scheme: String,
        var trusted_origin: String,
        var initial_keyring_xml: String,
        var passkey_rp_id: String = String(""),
        var passkey_rp_name: String = String(""),
        var passkey_origin: String = String(""),
        var external_shared_secret: String = String(""),
        var key_repo_owner: String = String(""),
        var default_registration_roles: String = String(""),
        var admin_policies: AdminPolicyMap = AdminPolicyMap(),
    ):
        self.grant_policy = grant_policy
        self.cookie_policy = cookie_policy^
        self.password_crypto = password_crypto
        self.bearer_lifetime_secs = bearer_lifetime_secs
        self.bearer_header_limit_bytes = bearer_header_limit_bytes
        self.auth_scheme = auth_scheme^
        self.trusted_origin = trusted_origin^
        self.initial_keyring_xml = initial_keyring_xml^
        self.passkey_rp_id = passkey_rp_id^
        self.passkey_rp_name = passkey_rp_name^
        self.passkey_origin = passkey_origin^
        self.external_shared_secret = external_shared_secret^
        self.key_repo_owner = key_repo_owner^
        self.default_registration_roles = default_registration_roles^
        self.admin_policies = admin_policies^

    def __init__(out self, *, copy: Self):
        self.grant_policy = copy.grant_policy
        self.cookie_policy = copy.cookie_policy.copy()
        self.password_crypto = copy.password_crypto
        self.bearer_lifetime_secs = copy.bearer_lifetime_secs
        self.bearer_header_limit_bytes = copy.bearer_header_limit_bytes
        self.auth_scheme = copy.auth_scheme.copy()
        self.trusted_origin = copy.trusted_origin.copy()
        self.initial_keyring_xml = copy.initial_keyring_xml.copy()
        self.passkey_rp_id = copy.passkey_rp_id.copy()
        self.passkey_rp_name = copy.passkey_rp_name.copy()
        self.passkey_origin = copy.passkey_origin.copy()
        self.external_shared_secret = copy.external_shared_secret.copy()
        self.key_repo_owner = copy.key_repo_owner.copy()
        self.default_registration_roles = copy.default_registration_roles.copy()
        self.admin_policies = copy.admin_policies.copy()
