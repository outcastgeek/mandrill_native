//! C-ABI structs, status codes, policy/capability bitmasks, and error mapping for
//! `effect_server_identity_bridge`.
//!
//! Every `#[repr(C)]` struct matches `include/effect_server_identity_bridge.h` and
//! `effect_server_identity/ffi.mojo` 1-for-1 with zero implicit padding.

use effect::memory::MemoryError;
use effect_server_identity::{CapabilityName, IdentityError};
use mojo_effect_bridge::abi::{MojoRegionUsage, MojoSlice};
use std::ffi::c_void;

// ---------------------------------------------------------------------------
// Policy & Capability Bitmasks (mirrored in Mojo `config.mojo`)
// ---------------------------------------------------------------------------

/// Enable cookie session policy (`POL_COOKIES`).
pub const POL_COOKIES: u32 = 1 << 0;
/// Enable bearer token policy (`POL_BEARER`).
pub const POL_BEARER: u32 = 1 << 1;
/// Enable WebAuthn passkeys policy (`POL_PASSKEYS`).
pub const POL_PASSKEYS: u32 = 1 << 2;
/// Enable browser origin/CSRF protection policy (`POL_BROWSER_CSRF`).
pub const POL_BROWSER_CSRF: u32 = 1 << 3;
/// Enable multi-factor authentication policy (`POL_MFA`).
pub const POL_MFA: u32 = 1 << 4;

/// Enable password registration and sign-in capability (`CAP_PASSWORD`).
pub const CAP_PASSWORD: u32 = 1 << 0;
/// Enable administrative account/role query and mutation capability (`CAP_ADMIN`).
pub const CAP_ADMIN: u32 = 1 << 1;
/// Enable external identity provider capability (`CAP_EXTERNAL`).
pub const CAP_EXTERNAL: u32 = 1 << 2;
/// Enable server-stored session capability (`CAP_SESSIONS`).
pub const CAP_SESSIONS: u32 = 1 << 3;
/// Enable consent and preference storage capability (`CAP_CONSENT`).
pub const CAP_CONSENT: u32 = 1 << 4;
/// Enable dynamic data-protection key-ring capability (`CAP_KEYRING`).
pub const CAP_KEYRING: u32 = 1 << 5;
/// Enable email/phone contact verification capability (`CAP_CONTACT`).
pub const CAP_CONTACT: u32 = 1 << 6;
/// Enable atomic account snapshot capability (`CAP_SNAPSHOTS`).
pub const CAP_SNAPSHOTS: u32 = 1 << 7;
/// Enable durable delivery/notification/job request capability (`CAP_REQUESTS`).
pub const CAP_REQUESTS: u32 = 1 << 8;

/// Cookie `SameSite=Strict` discriminant.
pub const COOKIE_SAMESITE_STRICT: u8 = 0;
/// Cookie `SameSite=Lax` discriminant.
pub const COOKIE_SAMESITE_LAX: u8 = 1;
/// Cookie `SameSite=None` discriminant.
pub const COOKIE_SAMESITE_NONE: u8 = 2;

/// `LoginOutcome` unset discriminant.
pub const LOGIN_OUTCOME_NONE: u8 = 0;
/// `LoginOutcome::Completed` discriminant.
pub const LOGIN_OUTCOME_COMPLETED: u8 = 1;
/// `LoginOutcome::Pending` discriminant.
pub const LOGIN_OUTCOME_PENDING: u8 = 2;
/// `LoginOutcome::Rejected` discriminant.
pub const LOGIN_OUTCOME_REJECTED: u8 = 3;

/// `CookieAuthentication::Missing` discriminant.
pub const COOKIE_AUTH_MISSING: u8 = 0;
/// `CookieAuthentication::Authenticated` discriminant.
pub const COOKIE_AUTH_AUTHENTICATED: u8 = 1;
/// `CookieAuthentication::Rejected` discriminant.
pub const COOKIE_AUTH_REJECTED: u8 = 2;

/// `PermissionTarget::Account` discriminant.
pub const PERM_TARGET_ACCOUNT: u8 = 0;
/// `PermissionTarget::Role` discriminant.
pub const PERM_TARGET_ROLE: u8 = 1;
/// `PermissionTarget::Accounts` discriminant.
pub const PERM_TARGET_ACCOUNTS: u8 = 2;
/// `PermissionTarget::Roles` discriminant.
pub const PERM_TARGET_ROLES: u8 = 3;
/// `PermissionTarget::Application` discriminant.
pub const PERM_TARGET_APPLICATION: u8 = 4;

/// `PermissionOperation::AccountsRead` discriminant.
pub const PERM_OP_ACCOUNTS_READ: u8 = 0;
/// `PermissionOperation::AccountMutation` discriminant.
pub const PERM_OP_ACCOUNT_MUTATION: u8 = 1;
/// `PermissionOperation::MembershipAdd` discriminant.
pub const PERM_OP_MEMBERSHIP_ADD: u8 = 2;
/// `PermissionOperation::MembershipRemove` discriminant.
pub const PERM_OP_MEMBERSHIP_REMOVE: u8 = 3;
/// `PermissionOperation::RolesRead` discriminant.
pub const PERM_OP_ROLES_READ: u8 = 4;
/// `PermissionOperation::RoleCreate` discriminant.
pub const PERM_OP_ROLE_CREATE: u8 = 5;
/// `PermissionOperation::RoleRename` discriminant.
pub const PERM_OP_ROLE_RENAME: u8 = 6;
/// `PermissionOperation::RoleDelete` discriminant.
pub const PERM_OP_ROLE_DELETE: u8 = 7;
/// `PermissionOperation::RoleClaimAdd` discriminant.
pub const PERM_OP_ROLE_CLAIM_ADD: u8 = 8;
/// `PermissionOperation::RoleClaimRemove` discriminant.
pub const PERM_OP_ROLE_CLAIM_REMOVE: u8 = 9;
/// `PermissionOperation::Application` discriminant.
pub const PERM_OP_APPLICATION: u8 = 10;

/// HTTP method mask: match any HTTP method (`METHOD_ANY`).
pub const METHOD_ANY: u16 = 0;
/// HTTP method mask: match `GET` (`METHOD_GET`).
pub const METHOD_GET: u16 = 1 << 0;
/// HTTP method mask: match `HEAD` (`METHOD_HEAD`).
pub const METHOD_HEAD: u16 = 1 << 1;
/// HTTP method mask: match `POST` (`METHOD_POST`).
pub const METHOD_POST: u16 = 1 << 2;
/// HTTP method mask: match `PUT` (`METHOD_PUT`).
pub const METHOD_PUT: u16 = 1 << 3;
/// HTTP method mask: match `PATCH` (`METHOD_PATCH`).
pub const METHOD_PATCH: u16 = 1 << 4;
/// HTTP method mask: match `DELETE` (`METHOD_DELETE`).
pub const METHOD_DELETE: u16 = 1 << 5;
/// HTTP method mask: match `OPTIONS` (`METHOD_OPTIONS`).
pub const METHOD_OPTIONS: u16 = 1 << 6;
/// Bitwise OR of all recognized `METHOD_*` flags.
pub const METHOD_MASK_ALL_KNOWN: u16 = METHOD_GET
    | METHOD_HEAD
    | METHOD_POST
    | METHOD_PUT
    | METHOD_PATCH
    | METHOD_DELETE
    | METHOD_OPTIONS;

/// Route matching mode: segment-aware path prefix (`MATCH_PREFIX`).
pub const MATCH_PREFIX: u8 = 0;
/// Route matching mode: exact path match (`MATCH_EXACT`).
pub const MATCH_EXACT: u8 = 1;
/// Route matching mode: authoritative `MatchedRouteId(u32)` match (`MATCH_ROUTE_ID`).
pub const MATCH_ROUTE_ID: u8 = 2;

/// `RoleClaimAuthorizationPolicy::require_authenticated_user()` (`AUTH_REQ_AUTHENTICATED`).
pub const AUTH_REQ_AUTHENTICATED: u8 = 0;
/// `RoleClaimAuthorizationPolicy::require_role(primary)` (`AUTH_REQ_ROLE`).
pub const AUTH_REQ_ROLE: u8 = 1;
/// `RoleClaimAuthorizationPolicy::require_claim(primary, secondary)` (`AUTH_REQ_CLAIM`).
pub const AUTH_REQ_CLAIM: u8 = 2;
/// `RoleClaimAuthorizationPolicy::require_claim_type(primary)` (`AUTH_REQ_CLAIM_TYPE`).
pub const AUTH_REQ_CLAIM_TYPE: u8 = 3;
/// `AuthorizationRequirement::Permission { claim_type: secondary_or_default, permission: primary }` (`AUTH_REQ_PERMISSION`).
pub const AUTH_REQ_PERMISSION: u8 = 4;
/// `RoleClaimAuthorizationPolicy::require_route_permission(primary, secondary)` (`AUTH_REQ_ROUTE_PERMISSION`).
pub const AUTH_REQ_ROUTE_PERMISSION: u8 = 5;

/// D19 `EndpointGroup::Registration` bitmask flag.
pub const ENDPOINT_GROUP_REGISTRATION: u32 = 1 << 0;
/// D19 `EndpointGroup::Login` bitmask flag.
pub const ENDPOINT_GROUP_LOGIN: u32 = 1 << 1;
/// D19 `EndpointGroup::Recovery` bitmask flag.
pub const ENDPOINT_GROUP_RECOVERY: u32 = 1 << 2;
/// D19 `EndpointGroup::Authenticator` bitmask flag.
pub const ENDPOINT_GROUP_AUTHENTICATOR: u32 = 1 << 3;
/// D19 `EndpointGroup::Passkeys` bitmask flag.
pub const ENDPOINT_GROUP_PASSKEYS: u32 = 1 << 4;
/// D19 `EndpointGroup::External` bitmask flag.
pub const ENDPOINT_GROUP_EXTERNAL: u32 = 1 << 5;
/// D19 `EndpointGroup::Management` bitmask flag.
pub const ENDPOINT_GROUP_MANAGEMENT: u32 = 1 << 6;
/// D19 `EndpointGroup::Logout` bitmask flag.
pub const ENDPOINT_GROUP_LOGOUT: u32 = 1 << 7;
/// D19 `EndpointGroup::Refresh` bitmask flag.
pub const ENDPOINT_GROUP_REFRESH: u32 = 1 << 8;
/// D19 `EndpointGroup::Antiforgery` bitmask flag.
pub const ENDPOINT_GROUP_ANTIFORGERY: u32 = 1 << 9;
/// Bitwise OR of all 10 D19 `EndpointGroup` flags.
pub const ENDPOINT_GROUP_ALL: u32 = ENDPOINT_GROUP_REGISTRATION
    | ENDPOINT_GROUP_LOGIN
    | ENDPOINT_GROUP_RECOVERY
    | ENDPOINT_GROUP_AUTHENTICATOR
    | ENDPOINT_GROUP_PASSKEYS
    | ENDPOINT_GROUP_EXTERNAL
    | ENDPOINT_GROUP_MANAGEMENT
    | ENDPOINT_GROUP_LOGOUT
    | ENDPOINT_GROUP_REFRESH
    | ENDPOINT_GROUP_ANTIFORGERY;

pub use mojo_effect_bridge::allocator::extension_id_fnv1a;

/// Exact extension ID matching `asgi.EXT_IDENTITY_GRANT = extension_id("effect.identity.grant")`.
pub const EXT_IDENTITY_GRANT: u64 = extension_id_fnv1a(b"effect.identity.grant");

/// Stable C-ABI status codes across `effect_server_identity_bridge`.
#[repr(i32)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum IdentityStatus {
    Ok = 0,
    Pending = 1,
    Invalid = 2,
    Configuration = 3,
    AdmissionFull = 4,
    AdmissionClosed = 5,
    MemoryNoSlot = 6,
    MemoryTooLarge = 7,
    MemoryBudget = 8,
    MemoryClosed = 9,
    MemoryBusy = 10,
    MissingCapability = 11,
    MissingPolicy = 12,
    WrongConfiguration = 13,
    Unauthorized = 14,
    StaleGrant = 15,
    NativeRejected = 16,
    StoreFailed = 17,
    SqlFailed = 18,
    PolicyRejected = 19,
    RecordFailed = 20,
    RecordBound = 21,
    RecordConflict = 22,
    InputFailed = 23,
    BearerFailed = 24,
    TicketFailed = 25,
    TokenFailed = 26,
    UnsupportedFeature = 27,
    Cancelled = 28,
    Defect = 29,
}

impl IdentityStatus {
    #[must_use]
    pub const fn as_i32(self) -> i32 {
        self as i32
    }

    #[must_use]
    pub const fn from_memory(err: MemoryError) -> Self {
        match err {
            MemoryError::NoSlot
            | MemoryError::CapacityExceeded { .. }
            | MemoryError::CollectionReservationFailed
            | MemoryError::OwnerLimit => Self::MemoryNoSlot,
            MemoryError::ValueTooLarge { .. } | MemoryError::ArithmeticOverflow => {
                Self::MemoryTooLarge
            }
            MemoryError::BudgetExceeded { .. }
            | MemoryError::Exhausted { .. }
            | MemoryError::BackingAllocationFailed
            | MemoryError::BackingExceedsBudget { .. } => Self::MemoryBudget,
            MemoryError::Closed | MemoryError::Sealed | MemoryError::PreparedOnly => {
                Self::MemoryClosed
            }
            MemoryError::Busy => Self::MemoryBusy,
            MemoryError::InvalidLayout
            | MemoryError::UnknownRegion(_)
            | MemoryError::DuplicateRegion(_)
            | MemoryError::UnsupportedAlignment { .. }
            | MemoryError::NotSealed
            | MemoryError::InvalidUtf8Boundary
            | MemoryError::InvalidRange
            | MemoryError::MissingRuntimeStorage
            | MemoryError::UnsupportedRunContract
            | MemoryError::ConstructionAlreadyBound
            | MemoryError::ConstructionUnbound
            | MemoryError::ConstructionDuplicateKey(_)
            | MemoryError::ConstructionMissingKey(_)
            | MemoryError::ConstructionTypeMismatch(_)
            | MemoryError::ConstructionAlreadyClaimed(_)
            | MemoryError::ControlPoolAlias => Self::Invalid,
        }
    }

    #[must_use]
    #[allow(clippy::missing_const_for_fn)]
    pub fn from_identity_error(err: &IdentityError) -> (Self, u16) {
        match err {
            IdentityError::Configuration(_) => (Self::Configuration, 400),
            IdentityError::Admission(adm) => match adm {
                effect::PreparedAdmissionError::Memory(mem) => (Self::from_memory(*mem), 503),
                effect::PreparedAdmissionError::Admission(
                    effect::AdmissionError::Full | effect::AdmissionError::Overflow,
                ) => (Self::AdmissionFull, 503),
                effect::PreparedAdmissionError::Admission(effect::AdmissionError::Closed) => {
                    (Self::AdmissionClosed, 503)
                }
            },
            IdentityError::MissingCapability(_) => (Self::MissingCapability, 501),
            IdentityError::MissingPolicy(_) => (Self::MissingPolicy, 501),
            IdentityError::WrongConfiguration => (Self::WrongConfiguration, 403),
            IdentityError::Unauthorized => (Self::Unauthorized, 401),
            IdentityError::StaleGrant => (Self::StaleGrant, 401),
            IdentityError::Native(_) => (Self::NativeRejected, 400),
            IdentityError::Store(_) => (Self::StoreFailed, 500),
            #[cfg(feature = "sqlx-turso")]
            IdentityError::Sql(_) => (Self::SqlFailed, 500),
            IdentityError::Policy(code) => (Self::PolicyRejected, code.as_u16()),
            #[cfg(feature = "sqlx-turso")]
            IdentityError::Record(rec) => match rec.as_ref() {
                effect_server_identity::store::records::RecordError::Bound => {
                    (Self::RecordBound, 413)
                }
                effect_server_identity::store::records::RecordError::Conflict => {
                    (Self::RecordConflict, 409)
                }
                effect_server_identity::store::records::RecordError::WrongConfiguration => {
                    (Self::WrongConfiguration, 403)
                }
                effect_server_identity::store::records::RecordError::Corrupt
                | effect_server_identity::store::records::RecordError::Codec(_)
                | effect_server_identity::store::records::RecordError::Sql(_) => {
                    (Self::RecordFailed, 500)
                }
            },
            IdentityError::Input(_) => (Self::InputFailed, 400),
            IdentityError::Bearer(_) => (Self::BearerFailed, 401),
            IdentityError::Ticket(_) => (Self::TicketFailed, 401),
            IdentityError::Token(_) => (Self::TokenFailed, 401),
        }
    }

    #[must_use]
    pub const fn capability_code(name: CapabilityName) -> u16 {
        match name {
            CapabilityName::Accounts => 1,
            CapabilityName::Sessions => 2,
            CapabilityName::Keys => 3,
            CapabilityName::Roles => 4,
            CapabilityName::Permissions => 5,
            CapabilityName::Challenges => 6,
            CapabilityName::Queries => 7,
            CapabilityName::Audit => 8,
            CapabilityName::Consent => 9,
            CapabilityName::Delivery => 10,
            CapabilityName::Notifications => 11,
            CapabilityName::Jobs => 12,
            CapabilityName::PersonalData => 13,
            CapabilityName::NativeUserQueries => 14,
            CapabilityName::NativeRoleQueries => 15,
        }
    }
}

/// Consumer-supplied Identity workload capacities (zero library defaults).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct IdentityCapacities {
    /// Maximum concurrently admitted Identity workflows.
    pub workflow_admission: u32,
    /// Maximum concurrent password-hashing workers (`<= max_blocking_threads` when nonzero).
    pub password_workers: u32,
    /// Maximum retained password-manager permits in `PreparedIdentityCrypto`.
    pub password_managers: u32,
    /// Optional consumer blocking-thread ceiling (`0` disables cross-check).
    pub max_blocking_threads: u32,
    /// Maximum concurrent store invocations in `PreparedIdentityInvocations`.
    pub invocations: u32,
    /// Maximum security records retained per concurrent invocation lane.
    pub security_records_per_invocation: u32,
    /// Maximum encoded byte capacity per security record buffer.
    pub security_record_bytes: u32,
    /// Maximum concurrent private record buffer leases.
    pub record_operations: u32,
    /// Maximum byte capacity per private record buffer.
    pub record_bytes: u32,
    /// Maximum pending passkey/account token challenges retained concurrently.
    pub challenge_capacity: u32,
    /// Maximum byte capacity per projected `EXT_IDENTITY_GRANT` ASGI scope payload buffer (`>= 32`).
    pub scope_payload_bytes: u32,
    /// Maximum regional `Text` scratch byte capacity per concurrent workflow in `REGION_ID_META`.
    pub result_text_bytes: u32,
    /// Bounded opaque grant slots budgeted per admitted lane (`workflow_admission + invocations`).
    pub grants_per_admitted_lane: u32,
}

/// Consumer-supplied 6-partition byte budget inside consumer's dedicated `Region[IdentitySegment]`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct IdentitySegmentBudget {
    pub total_segment_bytes: usize,
    pub alignment: usize,
    pub meta_bytes: usize,
    pub admission_bytes: usize,
    pub crypto_bytes: usize,
    pub invocations_bytes: usize,
    pub security_records_bytes: usize,
    pub records_bytes: usize,
}

impl IdentitySegmentBudget {
    #[must_use]
    pub const fn sub_partition_sum(&self) -> Option<usize> {
        let Some(s1) = self.meta_bytes.checked_add(self.admission_bytes) else {
            return None;
        };
        let Some(s2) = s1.checked_add(self.crypto_bytes) else {
            return None;
        };
        let Some(s3) = s2.checked_add(self.invocations_bytes) else {
            return None;
        };
        let Some(s4) = s3.checked_add(self.security_records_bytes) else {
            return None;
        };
        s4.checked_add(self.records_bytes)
    }
}

/// Exact checked minimum physical byte floors reported by `effect_identity_query_demand`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct IdentityDemand {
    pub required_alignment: usize,
    pub min_total_segment_bytes: usize,
    pub min_meta_bytes: usize,
    pub min_admission_bytes: usize,
    pub min_crypto_bytes: usize,
    pub min_invocations_bytes: usize,
    pub min_security_records_bytes: usize,
    pub min_records_bytes: usize,
}

/// Live per-partition memory report across all 6 disjoint Identity partitions.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct IdentityMemoryReport {
    pub committed_bytes: usize,
    pub root_control_bytes: usize,
    pub partition_storage_bytes: usize,
    pub meta: MojoRegionUsage,
    pub admission: MojoRegionUsage,
    pub crypto: MojoRegionUsage,
    pub invocations: MojoRegionUsage,
    pub security_records: MojoRegionUsage,
    pub records: MojoRegionUsage,
}

/// One server-configured authorization policy rule for an administrative `PERM_OP_*` operation.
///
/// Multiple rules with the same `op_kind` combine conjunctively into one
/// `RoleClaimAuthorizationPolicy`; any non-zero `require_recent` requires `RecentSelfGrant`.
/// Operations without any configured rule fail closed (`Unauthorized`).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct IdentityAdminPolicyRule {
    /// Operation discriminant (`PERM_OP_*`).
    pub op_kind: u8,
    /// Requirement kind discriminant (`AUTH_REQ_*`).
    pub req_kind: u8,
    /// Non-zero requires fresh `RecentSelfGrant` proof (rejecting ordinary `SelfGrant`).
    pub require_recent: u8,
    pub pad: [u8; 5],
    /// Primary UTF-8 operand (role name, permission value, claim type, etc.).
    pub primary: MojoSlice,
    /// Secondary UTF-8 operand (claim value, optional custom claim type, route path, etc.).
    pub secondary: MojoSlice,
}

/// One role-claim entry in a startup-only `IdentityBootstrapPlan`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct IdentityBootstrapRoleClaim {
    pub role_name: MojoSlice,
    pub claim_type: MojoSlice,
    pub claim_value: MojoSlice,
}

/// One bootstrap account + CSV roles entry in a startup-only `IdentityBootstrapPlan`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct IdentityBootstrapAccount {
    pub username: MojoSlice,
    pub password: MojoSlice,
    pub roles_csv: MojoSlice,
}

/// Startup-only bootstrap plan executed once via an unspent `IdentityBootstrapHandle`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct IdentityBootstrapPlan {
    pub roles_ptr: *const MojoSlice,
    pub roles_len: usize,
    pub role_claims_ptr: *const IdentityBootstrapRoleClaim,
    pub role_claims_len: usize,
    pub accounts_ptr: *const IdentityBootstrapAccount,
    pub accounts_len: usize,
}

/// Consumer-selected Identity service configuration passed at creation time.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct IdentityConfig {
    pub self_lifetime_secs: i64,
    pub recent_lifetime_secs: i64,
    pub session_lifetime_secs: u64,
    pub bearer_lifetime_secs: u64,
    pub cookie_header_limit_bytes: usize,
    pub bearer_header_limit_bytes: usize,
    pub password_hash_iterations: u32,
    pub enabled_policies: u32,
    pub enabled_capabilities: u32,
    pub cookie_same_site: u8,
    pub cookie_secure: u8,
    pub cookie_http_only: u8,
    pub cookie_allow_refresh: u8,
    pub auth_scheme: MojoSlice,
    pub cookie_name: MojoSlice,
    pub cookie_path: MojoSlice,
    pub trusted_origin: MojoSlice,
    pub initial_keyring_xml: MojoSlice,
    pub passkey_rp_id: MojoSlice,
    pub passkey_rp_name: MojoSlice,
    pub passkey_origin: MojoSlice,
    pub external_shared_secret: MojoSlice,
    pub key_repo_owner: MojoSlice,
    /// Comma-separated role names atomically assigned by server-owned registration (empty = none).
    pub default_registration_roles: MojoSlice,
    /// Server-configured administrative authorization policy rules (`AdminPolicyMap`).
    pub admin_policies_ptr: *const IdentityAdminPolicyRule,
    pub admin_policies_len: usize,
}

/// Unified asynchronous operation outcome returned by `effect_identity_op_poll`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct IdentityOpOutcome {
    pub status: i32,
    pub http_status: u16,
    pub outcome_kind: u8,
    pub bool_val: u8,
    pub primary_grant_id: u64,
    pub secondary_grant_id: u64,
    pub tertiary_grant_id: u64,
    pub user_id: [u8; 16],
    pub record_id: [u8; 16],
    pub result_handle: *mut c_void,
    pub aux_u64: u64,
}

// SAFETY: `result_handle` is either null or a uniquely owned regional `IdentityResultBuf` raw
// pointer allocated via `regional_into_raw` and transferred once via `IdentityOpHandle::poll`.
unsafe impl Send for IdentityOpOutcome {}

impl IdentityOpOutcome {
    #[must_use]
    pub const fn pending() -> Self {
        Self {
            status: IdentityStatus::Pending.as_i32(),
            http_status: 0,
            outcome_kind: 0,
            bool_val: 0,
            primary_grant_id: 0,
            secondary_grant_id: 0,
            tertiary_grant_id: 0,
            user_id: [0; 16],
            record_id: [0; 16],
            result_handle: core::ptr::null_mut(),
            aux_u64: 0,
        }
    }

    #[must_use]
    pub const fn ok() -> Self {
        Self {
            status: IdentityStatus::Ok.as_i32(),
            http_status: 200,
            outcome_kind: 0,
            bool_val: 0,
            primary_grant_id: 0,
            secondary_grant_id: 0,
            tertiary_grant_id: 0,
            user_id: [0; 16],
            record_id: [0; 16],
            result_handle: core::ptr::null_mut(),
            aux_u64: 0,
        }
    }

    #[must_use]
    pub const fn err(status: IdentityStatus, http_status: u16) -> Self {
        Self {
            status: status.as_i32(),
            http_status,
            outcome_kind: 0,
            bool_val: 0,
            primary_grant_id: 0,
            secondary_grant_id: 0,
            tertiary_grant_id: 0,
            user_id: [0; 16],
            record_id: [0; 16],
            result_handle: core::ptr::null_mut(),
            aux_u64: 0,
        }
    }

    #[must_use]
    #[allow(clippy::missing_const_for_fn)]
    pub fn from_identity_error(err: &IdentityError) -> Self {
        let (st, code) = IdentityStatus::from_identity_error(err);
        Self::err(st, code)
    }
}

/// One conjunctive `RoleClaimAuthorizationPolicy` requirement passed across the C-ABI.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct IdentityAuthRequirement {
    /// Requirement kind discriminant (`AUTH_REQ_*`).
    pub kind: u8,
    pub pad: [u8; 7],
    /// Primary UTF-8 operand:
    /// - `AUTH_REQ_AUTHENTICATED`: empty
    /// - `AUTH_REQ_ROLE`: role name
    /// - `AUTH_REQ_CLAIM`: claim type
    /// - `AUTH_REQ_CLAIM_TYPE`: claim type
    /// - `AUTH_REQ_PERMISSION`: permission value
    /// - `AUTH_REQ_ROUTE_PERMISSION`: HTTP method (e.g. `"POST"`)
    pub primary: MojoSlice,
    /// Secondary UTF-8 operand:
    /// - `AUTH_REQ_CLAIM`: claim value
    /// - `AUTH_REQ_PERMISSION`: optional custom claim type (empty selects default `"permission"`)
    /// - `AUTH_REQ_ROUTE_PERMISSION`: exact route path (e.g. `"/reports"`)
    /// - others: empty
    pub secondary: MojoSlice,
}

/// One route protection or explicit anonymous-exemption rule attached to `IdentityAsgiHook`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct IdentityProtectedRoute {
    pub path_prefix: MojoSlice,
    pub required_role: MojoSlice,
    pub required_permission: MojoSlice,
    pub requirements_ptr: *const IdentityAuthRequirement,
    pub requirements_len: usize,
    pub route_id: u32,
    pub method_mask: u16,
    pub require_auth: u8,
    pub require_csrf: u8,
    pub match_mode: u8,
    pub allow_anonymous: u8,
    pub pad: [u8; 6],
}

/// Configuration for mounting D19 `IdentityEndpoints` semantic groups under `route_prefix`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct IdentityEndpointConfig {
    /// Validated literal route prefix (e.g. `"/auth"` or `"/"`).
    pub route_prefix: MojoSlice,
    /// Explicit maximum request-body byte ceiling for JSON endpoint decoders (`> 0`).
    pub max_body_bytes: usize,
    /// Non-empty bitmask of `ENDPOINT_GROUP_*` semantic groups to mount.
    pub enabled_groups: u32,
    /// Explicit concurrent mounted-endpoint request budget (`> 0`).
    pub concurrent_requests: u32,
}

/// Consumer-supplied physical byte budget for a dedicated D19 `IdentityEndpoints` mount.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct IdentityEndpointBudget {
    pub total_bytes: usize,
    pub alignment: usize,
}

/// Exact upfront demand reported by `effect_identity_query_endpoint_demand` from
/// `PreparedWorkflowGroup::frame_demand`, `authorization_stage_demand`, and `cookie_stage_demand`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct IdentityEndpointDemand {
    pub required_alignment: usize,
    pub min_total_bytes: usize,
    pub mounted_route_count: usize,
    pub recipe_frame_count: usize,
    pub recipe_frame_bytes: usize,
    pub recipe_frame_align: usize,
    pub work_frame_count: usize,
    pub work_frame_bytes: usize,
    pub work_frame_align: usize,
    pub cleanup_frame_count: usize,
    pub cleanup_frame_bytes: usize,
    pub cleanup_frame_align: usize,
    pub detached_cancellations: usize,
}

/// Configuration for attaching `IdentityAsgiHook` to `AsgiExtensionList`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct IdentityAsgiHookConfig {
    pub enable_cookie_auth: u8,
    pub enable_bearer_auth: u8,
    pub enforce_global_csrf_on_unsafe: u8,
    pub pad: [u8; 5],
    pub routes: *const IdentityProtectedRoute,
    pub route_count: usize,
}

/// One HTTP header pair passed across C-ABI (e.g. for `authenticate_cookie`, `issue_antiforgery`).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct IdentityHeaderPair {
    pub name: MojoSlice,
    pub value: MojoSlice,
}

/// Static layout locks checked at Rust compile time (mirrored by Mojo `comptime assert`).
const _: () = {
    use core::mem::{align_of, offset_of, size_of};

    assert!(size_of::<IdentityCapacities>() == 52);
    assert!(align_of::<IdentityCapacities>() == 4);
    assert!(offset_of!(IdentityCapacities, workflow_admission) == 0);
    assert!(offset_of!(IdentityCapacities, password_workers) == 4);
    assert!(offset_of!(IdentityCapacities, password_managers) == 8);
    assert!(offset_of!(IdentityCapacities, max_blocking_threads) == 12);
    assert!(offset_of!(IdentityCapacities, invocations) == 16);
    assert!(offset_of!(IdentityCapacities, security_records_per_invocation) == 20);
    assert!(offset_of!(IdentityCapacities, security_record_bytes) == 24);
    assert!(offset_of!(IdentityCapacities, record_operations) == 28);
    assert!(offset_of!(IdentityCapacities, record_bytes) == 32);
    assert!(offset_of!(IdentityCapacities, challenge_capacity) == 36);
    assert!(offset_of!(IdentityCapacities, scope_payload_bytes) == 40);
    assert!(offset_of!(IdentityCapacities, result_text_bytes) == 44);
    assert!(offset_of!(IdentityCapacities, grants_per_admitted_lane) == 48);

    assert!(size_of::<IdentitySegmentBudget>() == 64);
    assert!(align_of::<IdentitySegmentBudget>() == 8);
    assert!(offset_of!(IdentitySegmentBudget, total_segment_bytes) == 0);
    assert!(offset_of!(IdentitySegmentBudget, alignment) == 8);
    assert!(offset_of!(IdentitySegmentBudget, meta_bytes) == 16);
    assert!(offset_of!(IdentitySegmentBudget, admission_bytes) == 24);
    assert!(offset_of!(IdentitySegmentBudget, crypto_bytes) == 32);
    assert!(offset_of!(IdentitySegmentBudget, invocations_bytes) == 40);
    assert!(offset_of!(IdentitySegmentBudget, security_records_bytes) == 48);
    assert!(offset_of!(IdentitySegmentBudget, records_bytes) == 56);

    assert!(size_of::<IdentityDemand>() == 64);
    assert!(align_of::<IdentityDemand>() == 8);
    assert!(offset_of!(IdentityDemand, required_alignment) == 0);
    assert!(offset_of!(IdentityDemand, min_total_segment_bytes) == 8);
    assert!(offset_of!(IdentityDemand, min_meta_bytes) == 16);
    assert!(offset_of!(IdentityDemand, min_admission_bytes) == 24);
    assert!(offset_of!(IdentityDemand, min_crypto_bytes) == 32);
    assert!(offset_of!(IdentityDemand, min_invocations_bytes) == 40);
    assert!(offset_of!(IdentityDemand, min_security_records_bytes) == 48);
    assert!(offset_of!(IdentityDemand, min_records_bytes) == 56);

    assert!(size_of::<IdentityMemoryReport>() == 216);
    assert!(align_of::<IdentityMemoryReport>() == 8);
    assert!(offset_of!(IdentityMemoryReport, committed_bytes) == 0);
    assert!(offset_of!(IdentityMemoryReport, root_control_bytes) == 8);
    assert!(offset_of!(IdentityMemoryReport, partition_storage_bytes) == 16);
    assert!(offset_of!(IdentityMemoryReport, meta) == 24);
    assert!(offset_of!(IdentityMemoryReport, admission) == 56);
    assert!(offset_of!(IdentityMemoryReport, crypto) == 88);
    assert!(offset_of!(IdentityMemoryReport, invocations) == 120);
    assert!(offset_of!(IdentityMemoryReport, security_records) == 152);
    assert!(offset_of!(IdentityMemoryReport, records) == 184);

    assert!(size_of::<IdentityAdminPolicyRule>() == 40);
    assert!(align_of::<IdentityAdminPolicyRule>() == 8);
    assert!(offset_of!(IdentityAdminPolicyRule, op_kind) == 0);
    assert!(offset_of!(IdentityAdminPolicyRule, req_kind) == 1);
    assert!(offset_of!(IdentityAdminPolicyRule, require_recent) == 2);
    assert!(offset_of!(IdentityAdminPolicyRule, pad) == 3);
    assert!(offset_of!(IdentityAdminPolicyRule, primary) == 8);
    assert!(offset_of!(IdentityAdminPolicyRule, secondary) == 24);

    assert!(size_of::<IdentityBootstrapRoleClaim>() == 48);
    assert!(align_of::<IdentityBootstrapRoleClaim>() == 8);
    assert!(offset_of!(IdentityBootstrapRoleClaim, role_name) == 0);
    assert!(offset_of!(IdentityBootstrapRoleClaim, claim_type) == 16);
    assert!(offset_of!(IdentityBootstrapRoleClaim, claim_value) == 32);

    assert!(size_of::<IdentityBootstrapAccount>() == 48);
    assert!(align_of::<IdentityBootstrapAccount>() == 8);
    assert!(offset_of!(IdentityBootstrapAccount, username) == 0);
    assert!(offset_of!(IdentityBootstrapAccount, password) == 16);
    assert!(offset_of!(IdentityBootstrapAccount, roles_csv) == 32);

    assert!(size_of::<IdentityBootstrapPlan>() == 48);
    assert!(align_of::<IdentityBootstrapPlan>() == 8);
    assert!(offset_of!(IdentityBootstrapPlan, roles_ptr) == 0);
    assert!(offset_of!(IdentityBootstrapPlan, roles_len) == 8);
    assert!(offset_of!(IdentityBootstrapPlan, role_claims_ptr) == 16);
    assert!(offset_of!(IdentityBootstrapPlan, role_claims_len) == 24);
    assert!(offset_of!(IdentityBootstrapPlan, accounts_ptr) == 32);
    assert!(offset_of!(IdentityBootstrapPlan, accounts_len) == 40);

    assert!(size_of::<IdentityConfig>() == 256);
    assert!(align_of::<IdentityConfig>() == 8);
    assert!(offset_of!(IdentityConfig, self_lifetime_secs) == 0);
    assert!(offset_of!(IdentityConfig, recent_lifetime_secs) == 8);
    assert!(offset_of!(IdentityConfig, session_lifetime_secs) == 16);
    assert!(offset_of!(IdentityConfig, bearer_lifetime_secs) == 24);
    assert!(offset_of!(IdentityConfig, cookie_header_limit_bytes) == 32);
    assert!(offset_of!(IdentityConfig, bearer_header_limit_bytes) == 40);
    assert!(offset_of!(IdentityConfig, password_hash_iterations) == 48);
    assert!(offset_of!(IdentityConfig, enabled_policies) == 52);
    assert!(offset_of!(IdentityConfig, enabled_capabilities) == 56);
    assert!(offset_of!(IdentityConfig, cookie_same_site) == 60);
    assert!(offset_of!(IdentityConfig, cookie_secure) == 61);
    assert!(offset_of!(IdentityConfig, cookie_http_only) == 62);
    assert!(offset_of!(IdentityConfig, cookie_allow_refresh) == 63);
    assert!(offset_of!(IdentityConfig, auth_scheme) == 64);
    assert!(offset_of!(IdentityConfig, cookie_name) == 80);
    assert!(offset_of!(IdentityConfig, cookie_path) == 96);
    assert!(offset_of!(IdentityConfig, trusted_origin) == 112);
    assert!(offset_of!(IdentityConfig, initial_keyring_xml) == 128);
    assert!(offset_of!(IdentityConfig, passkey_rp_id) == 144);
    assert!(offset_of!(IdentityConfig, passkey_rp_name) == 160);
    assert!(offset_of!(IdentityConfig, passkey_origin) == 176);
    assert!(offset_of!(IdentityConfig, external_shared_secret) == 192);
    assert!(offset_of!(IdentityConfig, key_repo_owner) == 208);
    assert!(offset_of!(IdentityConfig, default_registration_roles) == 224);
    assert!(offset_of!(IdentityConfig, admin_policies_ptr) == 240);
    assert!(offset_of!(IdentityConfig, admin_policies_len) == 248);

    assert!(size_of::<IdentityOpOutcome>() == 80);
    assert!(align_of::<IdentityOpOutcome>() == 8);
    assert!(offset_of!(IdentityOpOutcome, status) == 0);
    assert!(offset_of!(IdentityOpOutcome, http_status) == 4);
    assert!(offset_of!(IdentityOpOutcome, outcome_kind) == 6);
    assert!(offset_of!(IdentityOpOutcome, bool_val) == 7);
    assert!(offset_of!(IdentityOpOutcome, primary_grant_id) == 8);
    assert!(offset_of!(IdentityOpOutcome, secondary_grant_id) == 16);
    assert!(offset_of!(IdentityOpOutcome, tertiary_grant_id) == 24);
    assert!(offset_of!(IdentityOpOutcome, user_id) == 32);
    assert!(offset_of!(IdentityOpOutcome, record_id) == 48);
    assert!(offset_of!(IdentityOpOutcome, result_handle) == 64);
    assert!(offset_of!(IdentityOpOutcome, aux_u64) == 72);

    assert!(size_of::<IdentityAuthRequirement>() == 40);
    assert!(align_of::<IdentityAuthRequirement>() == 8);
    assert!(offset_of!(IdentityAuthRequirement, kind) == 0);
    assert!(offset_of!(IdentityAuthRequirement, pad) == 1);
    assert!(offset_of!(IdentityAuthRequirement, primary) == 8);
    assert!(offset_of!(IdentityAuthRequirement, secondary) == 24);

    assert!(size_of::<IdentityProtectedRoute>() == 80);
    assert!(align_of::<IdentityProtectedRoute>() == 8);
    assert!(offset_of!(IdentityProtectedRoute, path_prefix) == 0);
    assert!(offset_of!(IdentityProtectedRoute, required_role) == 16);
    assert!(offset_of!(IdentityProtectedRoute, required_permission) == 32);
    assert!(offset_of!(IdentityProtectedRoute, requirements_ptr) == 48);
    assert!(offset_of!(IdentityProtectedRoute, requirements_len) == 56);
    assert!(offset_of!(IdentityProtectedRoute, route_id) == 64);
    assert!(offset_of!(IdentityProtectedRoute, method_mask) == 68);
    assert!(offset_of!(IdentityProtectedRoute, require_auth) == 70);
    assert!(offset_of!(IdentityProtectedRoute, require_csrf) == 71);
    assert!(offset_of!(IdentityProtectedRoute, match_mode) == 72);
    assert!(offset_of!(IdentityProtectedRoute, allow_anonymous) == 73);
    assert!(offset_of!(IdentityProtectedRoute, pad) == 74);

    assert!(size_of::<IdentityEndpointConfig>() == 32);
    assert!(align_of::<IdentityEndpointConfig>() == 8);
    assert!(offset_of!(IdentityEndpointConfig, route_prefix) == 0);
    assert!(offset_of!(IdentityEndpointConfig, max_body_bytes) == 16);
    assert!(offset_of!(IdentityEndpointConfig, enabled_groups) == 24);
    assert!(offset_of!(IdentityEndpointConfig, concurrent_requests) == 28);

    assert!(size_of::<IdentityEndpointBudget>() == 16);
    assert!(align_of::<IdentityEndpointBudget>() == 8);
    assert!(offset_of!(IdentityEndpointBudget, total_bytes) == 0);
    assert!(offset_of!(IdentityEndpointBudget, alignment) == 8);

    assert!(size_of::<IdentityEndpointDemand>() == 104);
    assert!(align_of::<IdentityEndpointDemand>() == 8);
    assert!(offset_of!(IdentityEndpointDemand, required_alignment) == 0);
    assert!(offset_of!(IdentityEndpointDemand, min_total_bytes) == 8);
    assert!(offset_of!(IdentityEndpointDemand, mounted_route_count) == 16);
    assert!(offset_of!(IdentityEndpointDemand, recipe_frame_count) == 24);
    assert!(offset_of!(IdentityEndpointDemand, recipe_frame_bytes) == 32);
    assert!(offset_of!(IdentityEndpointDemand, recipe_frame_align) == 40);
    assert!(offset_of!(IdentityEndpointDemand, work_frame_count) == 48);
    assert!(offset_of!(IdentityEndpointDemand, work_frame_bytes) == 56);
    assert!(offset_of!(IdentityEndpointDemand, work_frame_align) == 64);
    assert!(offset_of!(IdentityEndpointDemand, cleanup_frame_count) == 72);
    assert!(offset_of!(IdentityEndpointDemand, cleanup_frame_bytes) == 80);
    assert!(offset_of!(IdentityEndpointDemand, cleanup_frame_align) == 88);
    assert!(offset_of!(IdentityEndpointDemand, detached_cancellations) == 96);

    assert!(size_of::<IdentityAsgiHookConfig>() == 24);
    assert!(align_of::<IdentityAsgiHookConfig>() == 8);
    assert!(offset_of!(IdentityAsgiHookConfig, enable_cookie_auth) == 0);
    assert!(offset_of!(IdentityAsgiHookConfig, enable_bearer_auth) == 1);
    assert!(offset_of!(IdentityAsgiHookConfig, enforce_global_csrf_on_unsafe) == 2);
    assert!(offset_of!(IdentityAsgiHookConfig, pad) == 3);
    assert!(offset_of!(IdentityAsgiHookConfig, routes) == 8);
    assert!(offset_of!(IdentityAsgiHookConfig, route_count) == 16);

    assert!(size_of::<IdentityHeaderPair>() == 32);
    assert!(align_of::<IdentityHeaderPair>() == 8);
    assert!(offset_of!(IdentityHeaderPair, name) == 0);
    assert!(offset_of!(IdentityHeaderPair, value) == 16);
};
