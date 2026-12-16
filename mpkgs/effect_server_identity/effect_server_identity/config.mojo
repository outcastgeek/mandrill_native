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

# Authoritative fixed binary header size preceding `username || roles_csv || perms_csv`
# in the `EXT_IDENTITY_GRANT` ASGI scope payload (`rust/src/grants.rs::SCOPE_HEADER_BYTES`).
comptime IDENTITY_SCOPE_HEADER_BYTES = 32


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
