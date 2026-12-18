"""C-ABI structs, comptime layout locks, and thin `external_call` bindings for `effect_server_identity_bridge`.

Mirrors `mpkgs/effect_server_identity/include/effect_server_identity_bridge.h` and
`mpkgs/effect_server_identity/rust/src/abi.rs` 1-for-1. `assert_identity_c_abi_layouts()`
enforces exact size and alignment at compile time so ABI drift cannot compile.
"""

from std.collections import Array
from std.ffi import c_size_t, external_call
from std.sys import align_of, size_of
from effect.core.capture import UnsafeAuditedCapture
from .config import (
    AUTH_REQ_AUTHENTICATED,
    AUTH_REQ_CLAIM,
    AUTH_REQ_CLAIM_TYPE,
    AUTH_REQ_PERMISSION,
    AUTH_REQ_ROLE,
    AUTH_REQ_ROUTE_PERMISSION,
    IdentityCapacity,
    IdentitySegmentBudget,
)

# Status codes matching `IdentityStatus` in `rust/src/abi.rs`
comptime IDENTITY_OK = Int32(0)
comptime IDENTITY_PENDING = Int32(1)
comptime IDENTITY_ERR_INVALID = Int32(2)
comptime IDENTITY_ERR_CONFIGURATION = Int32(3)
comptime IDENTITY_ERR_ADMISSION_FULL = Int32(4)
comptime IDENTITY_ERR_ADMISSION_CLOSED = Int32(5)
comptime IDENTITY_ERR_MEMORY_NO_SLOT = Int32(6)
comptime IDENTITY_ERR_MEMORY_TOO_LARGE = Int32(7)
comptime IDENTITY_ERR_MEMORY_BUDGET = Int32(8)
comptime IDENTITY_ERR_MEMORY_CLOSED = Int32(9)
comptime IDENTITY_ERR_MEMORY_BUSY = Int32(10)
comptime IDENTITY_ERR_MISSING_CAPABILITY = Int32(11)
comptime IDENTITY_ERR_MISSING_POLICY = Int32(12)
comptime IDENTITY_ERR_WRONG_CONFIGURATION = Int32(13)
comptime IDENTITY_ERR_UNAUTHORIZED = Int32(14)
comptime IDENTITY_ERR_STALE_GRANT = Int32(15)
comptime IDENTITY_ERR_NATIVE_REJECTED = Int32(16)
comptime IDENTITY_ERR_STORE_FAILED = Int32(17)
comptime IDENTITY_ERR_SQL_FAILED = Int32(18)
comptime IDENTITY_ERR_POLICY_REJECTED = Int32(19)
comptime IDENTITY_ERR_RECORD_FAILED = Int32(20)
comptime IDENTITY_ERR_RECORD_BOUND = Int32(21)
comptime IDENTITY_ERR_RECORD_CONFLICT = Int32(22)
comptime IDENTITY_ERR_INPUT_FAILED = Int32(23)
comptime IDENTITY_ERR_BEARER_FAILED = Int32(24)
comptime IDENTITY_ERR_TICKET_FAILED = Int32(25)
comptime IDENTITY_ERR_TOKEN_FAILED = Int32(26)
comptime IDENTITY_ERR_UNSUPPORTED_FEATURE = Int32(27)
comptime IDENTITY_ERR_CANCELLED = Int32(28)
comptime IDENTITY_ERR_DEFECT = Int32(29)

# Outcome discriminants
comptime LOGIN_OUTCOME_NONE = UInt8(0)
comptime LOGIN_OUTCOME_COMPLETED = UInt8(1)
comptime LOGIN_OUTCOME_PENDING = UInt8(2)
comptime LOGIN_OUTCOME_REJECTED = UInt8(3)

comptime COOKIE_AUTH_MISSING = UInt8(0)
comptime COOKIE_AUTH_AUTHENTICATED = UInt8(1)
comptime COOKIE_AUTH_REJECTED = UInt8(2)

# HTTP method bitmask flags for `CIdentityProtectedRoute.method_mask` (`0` = any method)
comptime METHOD_ANY = UInt16(0)
comptime METHOD_GET = UInt16(1) << UInt16(0)
comptime METHOD_HEAD = UInt16(1) << UInt16(1)
comptime METHOD_POST = UInt16(1) << UInt16(2)
comptime METHOD_PUT = UInt16(1) << UInt16(3)
comptime METHOD_PATCH = UInt16(1) << UInt16(4)
comptime METHOD_DELETE = UInt16(1) << UInt16(5)
comptime METHOD_OPTIONS = UInt16(1) << UInt16(6)
comptime METHOD_MASK_ALL_KNOWN = (
    METHOD_GET
    | METHOD_HEAD
    | METHOD_POST
    | METHOD_PUT
    | METHOD_PATCH
    | METHOD_DELETE
    | METHOD_OPTIONS
)

# Route matching mode discriminants for `CIdentityProtectedRoute.match_mode`
comptime MATCH_PREFIX = UInt8(0)
comptime MATCH_EXACT = UInt8(1)
comptime MATCH_ROUTE_ID = UInt8(2)

# `RoleClaimAuthorizationPolicy` requirement discriminants re-exported from `.config`.

# D19 `EndpointGroup` bitmask flags matching `crates/effect_server_identity::endpoints::EndpointGroup`
comptime ENDPOINT_GROUP_REGISTRATION = UInt32(1) << UInt32(0)
comptime ENDPOINT_GROUP_LOGIN = UInt32(1) << UInt32(1)
comptime ENDPOINT_GROUP_RECOVERY = UInt32(1) << UInt32(2)
comptime ENDPOINT_GROUP_AUTHENTICATOR = UInt32(1) << UInt32(3)
comptime ENDPOINT_GROUP_PASSKEYS = UInt32(1) << UInt32(4)
comptime ENDPOINT_GROUP_EXTERNAL = UInt32(1) << UInt32(5)
comptime ENDPOINT_GROUP_MANAGEMENT = UInt32(1) << UInt32(6)
comptime ENDPOINT_GROUP_LOGOUT = UInt32(1) << UInt32(7)
comptime ENDPOINT_GROUP_REFRESH = UInt32(1) << UInt32(8)
comptime ENDPOINT_GROUP_ANTIFORGERY = UInt32(1) << UInt32(9)
comptime ENDPOINT_GROUP_ALL = (
    ENDPOINT_GROUP_REGISTRATION
    | ENDPOINT_GROUP_LOGIN
    | ENDPOINT_GROUP_RECOVERY
    | ENDPOINT_GROUP_AUTHENTICATOR
    | ENDPOINT_GROUP_PASSKEYS
    | ENDPOINT_GROUP_EXTERNAL
    | ENDPOINT_GROUP_MANAGEMENT
    | ENDPOINT_GROUP_LOGOUT
    | ENDPOINT_GROUP_REFRESH
    | ENDPOINT_GROUP_ANTIFORGERY
)

# C function pointer aliases (thin C ABI)
comptime CIdentityAllocFn = def(
    c_size_t, c_size_t, c_size_t, Pointer[Int32, MutUnsafeUntrackedOrigin]
) abi(.c) thin -> c_size_t
comptime CIdentityDeallocFn = def(
    c_size_t, c_size_t, c_size_t, c_size_t
) abi(.c) thin -> None
comptime CIdentityDropCtxFn = def(c_size_t) abi(.c) thin -> None
comptime CIdentityWakeFn = def(c_size_t) abi(.c) thin -> None


@fieldwise_init
struct CIdentitySlice(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var data: c_size_t
    var len: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def empty() -> Self:
        return Self(c_size_t(0), c_size_t(0))

    @staticmethod
    def from_static(s: StaticString) -> Self:
        var raw = s.as_bytes()
        if len(raw) == 0:
            return Self.empty()
        return Self(c_size_t(Int(raw.unsafe_ptr())), c_size_t(len(raw)))

    @staticmethod
    def from_span[origin: ImmOrigin](span: Span[UInt8, origin]) -> Self:
        if len(span) == 0:
            return Self.empty()
        return Self(c_size_t(Int(span.unsafe_ptr())), c_size_t(len(span)))

    def to_string(self) -> String:
        if self.data == c_size_t(0) or self.len == c_size_t(0):
            return String("")
        var ptr = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(self.data)
        )
        var sp = Span[UInt8, ImmUnsafeUntrackedOrigin](
            unsafe_ptr=ptr, length=Int(self.len)
        )
        return String(StringSpan(unsafe_from_utf8=sp))

    def to_bytes(self) -> List[UInt8]:
        var n = Int(self.len)
        var out = List[UInt8](capacity=n)
        if self.data == c_size_t(0) or n == 0:
            return out^
        var ptr = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(self.data)
        )
        for i in range(n):
            out.append(ptr[unsafe_offset=i])
        return out^


@fieldwise_init
struct CIdentityAllocatorVTable(Copyable, ImplicitlyCopyable, Movable):
    var ctx: c_size_t
    var allocate: CIdentityAllocFn
    var deallocate: CIdentityDeallocFn
    var drop_ctx: CIdentityDropCtxFn


@fieldwise_init
struct CIdentityRegionUsage(Copyable, ImplicitlyCopyable, Movable):
    var capacity_bytes: c_size_t
    var active_bytes: c_size_t
    var peak_bytes: c_size_t
    var refusals: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(c_size_t(0), c_size_t(0), c_size_t(0), c_size_t(0))


@fieldwise_init
struct CIdentityCapacities(Copyable, ImplicitlyCopyable, Movable):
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
    def from_config(c: IdentityCapacity) -> Self:
        return Self(
            c.workflow_admission,
            c.password_workers,
            c.password_managers,
            c.max_blocking_threads,
            c.invocations,
            c.security_records_per_invocation,
            c.security_record_bytes,
            c.record_operations,
            c.record_bytes,
            c.challenge_capacity,
            c.scope_payload_bytes,
            c.result_text_bytes,
            c.grants_per_admitted_lane,
        )


@fieldwise_init
struct CIdentitySegmentBudget(Copyable, ImplicitlyCopyable, Movable):
    var total_segment_bytes: c_size_t
    var alignment: c_size_t
    var meta_bytes: c_size_t
    var admission_bytes: c_size_t
    var crypto_bytes: c_size_t
    var invocations_bytes: c_size_t
    var security_records_bytes: c_size_t
    var records_bytes: c_size_t

    @staticmethod
    def from_config(b: IdentitySegmentBudget) -> Self:
        return Self(
            c_size_t(b.total_segment_bytes),
            c_size_t(b.alignment),
            c_size_t(b.meta_bytes),
            c_size_t(b.admission_bytes),
            c_size_t(b.crypto_bytes),
            c_size_t(b.invocations_bytes),
            c_size_t(b.security_records_bytes),
            c_size_t(b.records_bytes),
        )


@fieldwise_init
struct CIdentityDemand(Copyable, ImplicitlyCopyable, Movable):
    var required_alignment: c_size_t
    var min_total_segment_bytes: c_size_t
    var min_meta_bytes: c_size_t
    var min_admission_bytes: c_size_t
    var min_crypto_bytes: c_size_t
    var min_invocations_bytes: c_size_t
    var min_security_records_bytes: c_size_t
    var min_records_bytes: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
        )


@fieldwise_init
struct CIdentityMemoryReport(Copyable, ImplicitlyCopyable, Movable):
    var committed_bytes: c_size_t
    var root_control_bytes: c_size_t
    var partition_storage_bytes: c_size_t
    var meta: CIdentityRegionUsage
    var admission: CIdentityRegionUsage
    var crypto: CIdentityRegionUsage
    var invocations: CIdentityRegionUsage
    var security_records: CIdentityRegionUsage
    var records: CIdentityRegionUsage

    @staticmethod
    def zeroed() -> Self:
        return Self(
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            CIdentityRegionUsage.zeroed(),
            CIdentityRegionUsage.zeroed(),
            CIdentityRegionUsage.zeroed(),
            CIdentityRegionUsage.zeroed(),
            CIdentityRegionUsage.zeroed(),
            CIdentityRegionUsage.zeroed(),
        )


@fieldwise_init
struct CIdentityAdminPolicyRule(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var op_kind: UInt8
    var req_kind: UInt8
    var require_recent: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var primary: CIdentitySlice
    var secondary: CIdentitySlice

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct CIdentityBootstrapRoleClaim(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var role_name: CIdentitySlice
    var claim_type: CIdentitySlice
    var claim_value: CIdentitySlice

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct CIdentityBootstrapAccount(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var username: CIdentitySlice
    var password: CIdentitySlice
    var roles_csv: CIdentitySlice

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct CIdentityBootstrapPlan(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var roles_ptr: c_size_t
    var roles_len: c_size_t
    var role_claims_ptr: c_size_t
    var role_claims_len: c_size_t
    var accounts_ptr: c_size_t
    var accounts_len: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct CIdentityConfig(Copyable, ImplicitlyCopyable, Movable):
    var self_lifetime_secs: Int64
    var recent_lifetime_secs: Int64
    var session_lifetime_secs: UInt64
    var bearer_lifetime_secs: UInt64
    var cookie_header_limit_bytes: c_size_t
    var bearer_header_limit_bytes: c_size_t
    var password_hash_iterations: UInt32
    var enabled_policies: UInt32
    var enabled_capabilities: UInt32
    var cookie_same_site: UInt8
    var cookie_secure: UInt8
    var cookie_http_only: UInt8
    var cookie_allow_refresh: UInt8
    var auth_scheme: CIdentitySlice
    var cookie_name: CIdentitySlice
    var cookie_path: CIdentitySlice
    var trusted_origin: CIdentitySlice
    var initial_keyring_xml: CIdentitySlice
    var passkey_rp_id: CIdentitySlice
    var passkey_rp_name: CIdentitySlice
    var passkey_origin: CIdentitySlice
    var external_shared_secret: CIdentitySlice
    var key_repo_owner: CIdentitySlice
    var default_registration_roles: CIdentitySlice
    var admin_policies_ptr: c_size_t
    var admin_policies_len: c_size_t


@fieldwise_init
struct CIdentityOpOutcome(Copyable, Movable):
    var status: Int32
    var http_status: UInt16
    var outcome_kind: UInt8
    var bool_val: UInt8
    var primary_grant_id: UInt64
    var secondary_grant_id: UInt64
    var tertiary_grant_id: UInt64
    var user_id: Array[UInt8, 16]
    var record_id: Array[UInt8, 16]
    var result_handle: c_size_t
    var aux_u64: UInt64

    @staticmethod
    def zeroed() -> Self:
        return Self(
            IDENTITY_PENDING,
            UInt16(0),
            UInt8(0),
            UInt8(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            Array[UInt8, 16](fill=UInt8(0)),
            Array[UInt8, 16](fill=UInt8(0)),
            c_size_t(0),
            UInt64(0),
        )


@fieldwise_init
struct CIdentityAuthRequirement(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var kind: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var pad5: UInt8
    var pad6: UInt8
    var primary: CIdentitySlice
    var secondary: CIdentitySlice

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct CIdentityProtectedRoute(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var path_prefix: CIdentitySlice
    var required_role: CIdentitySlice
    var required_permission: CIdentitySlice
    var requirements_ptr: c_size_t
    var requirements_len: c_size_t
    var route_id: UInt32
    var method_mask: UInt16
    var require_auth: UInt8
    var require_csrf: UInt8
    var match_mode: UInt8
    var allow_anonymous: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var pad5: UInt8

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct CIdentityEndpointConfig(Copyable, ImplicitlyCopyable, Movable):
    var route_prefix: CIdentitySlice
    var max_body_bytes: c_size_t
    var enabled_groups: UInt32
    var concurrent_requests: UInt32


@fieldwise_init
struct CIdentityEndpointBudget(Copyable, ImplicitlyCopyable, Movable):
    var total_bytes: c_size_t
    var alignment: c_size_t


@fieldwise_init
struct CIdentityEndpointDemand(Copyable, ImplicitlyCopyable, Movable):
    var required_alignment: c_size_t
    var min_total_bytes: c_size_t
    var mounted_route_count: c_size_t
    var recipe_frame_count: c_size_t
    var recipe_frame_bytes: c_size_t
    var recipe_frame_align: c_size_t
    var work_frame_count: c_size_t
    var work_frame_bytes: c_size_t
    var work_frame_align: c_size_t
    var cleanup_frame_count: c_size_t
    var cleanup_frame_bytes: c_size_t
    var cleanup_frame_align: c_size_t
    var detached_cancellations: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
        )


@fieldwise_init
struct CIdentityAsgiHookConfig(Copyable, ImplicitlyCopyable, Movable):
    var enable_cookie_auth: UInt8
    var enable_bearer_auth: UInt8
    var enforce_global_csrf_on_unsafe: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var routes: c_size_t
    var route_count: c_size_t


@fieldwise_init
struct CIdentityHeaderPair(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var name: CIdentitySlice
    var value: CIdentitySlice

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


def assert_identity_c_abi_layouts():
    """Compile-time C-ABI layout lock matching Rust `rust/src/abi.rs` 1-for-1.
    """
    comptime assert size_of[CIdentitySlice]() == 16
    comptime assert align_of[CIdentitySlice]() == 8
    comptime assert size_of[CIdentityAllocatorVTable]() == 32
    comptime assert align_of[CIdentityAllocatorVTable]() == 8
    comptime assert size_of[CIdentityRegionUsage]() == 32
    comptime assert align_of[CIdentityRegionUsage]() == 8
    comptime assert size_of[CIdentityCapacities]() == 52
    comptime assert align_of[CIdentityCapacities]() == 4
    comptime assert size_of[CIdentitySegmentBudget]() == 64
    comptime assert align_of[CIdentitySegmentBudget]() == 8
    comptime assert size_of[CIdentityDemand]() == 64
    comptime assert align_of[CIdentityDemand]() == 8
    comptime assert size_of[CIdentityMemoryReport]() == 216
    comptime assert align_of[CIdentityMemoryReport]() == 8
    comptime assert size_of[CIdentityAdminPolicyRule]() == 40
    comptime assert align_of[CIdentityAdminPolicyRule]() == 8
    comptime assert size_of[CIdentityBootstrapRoleClaim]() == 48
    comptime assert align_of[CIdentityBootstrapRoleClaim]() == 8
    comptime assert size_of[CIdentityBootstrapAccount]() == 48
    comptime assert align_of[CIdentityBootstrapAccount]() == 8
    comptime assert size_of[CIdentityBootstrapPlan]() == 48
    comptime assert align_of[CIdentityBootstrapPlan]() == 8
    comptime assert size_of[CIdentityConfig]() == 256
    comptime assert align_of[CIdentityConfig]() == 8
    comptime assert size_of[CIdentityOpOutcome]() == 80
    comptime assert align_of[CIdentityOpOutcome]() == 8
    comptime assert size_of[CIdentityAuthRequirement]() == 40
    comptime assert align_of[CIdentityAuthRequirement]() == 8
    comptime assert size_of[CIdentityProtectedRoute]() == 80
    comptime assert align_of[CIdentityProtectedRoute]() == 8
    comptime assert size_of[CIdentityEndpointConfig]() == 32
    comptime assert align_of[CIdentityEndpointConfig]() == 8
    comptime assert size_of[CIdentityEndpointBudget]() == 16
    comptime assert align_of[CIdentityEndpointBudget]() == 8
    comptime assert size_of[CIdentityEndpointDemand]() == 104
    comptime assert align_of[CIdentityEndpointDemand]() == 8
    comptime assert size_of[CIdentityAsgiHookConfig]() == 24
    comptime assert align_of[CIdentityAsgiHookConfig]() == 8
    comptime assert size_of[CIdentityHeaderPair]() == 32
    comptime assert align_of[CIdentityHeaderPair]() == 8


# ---------------------------------------------------------------------------
# 1. Demand & Volatile Zeroing
# ---------------------------------------------------------------------------


def ffi_identity_query_demand(
    capacities: CIdentityCapacities, mut out_demand: CIdentityDemand
) -> Int32:
    assert_identity_c_abi_layouts()
    var cap = capacities
    return external_call["effect_identity_query_demand", Int32](
        Pointer(to=cap), Pointer(to=out_demand)
    )


def ffi_identity_zeroize_bytes(ptr: c_size_t, length: c_size_t):
    external_call["effect_identity_zeroize_bytes", NoneType](ptr, length)


# ---------------------------------------------------------------------------
# 2. Lifecycle, SQLx Migration Info & Memory Telemetry
# ---------------------------------------------------------------------------


def ffi_identity_create_memory(
    vtable: CIdentityAllocatorVTable,
    shared_tokio: c_size_t,
    capacities: CIdentityCapacities,
    budget: CIdentitySegmentBudget,
    config: CIdentityConfig,
    mut out_status: Int32,
) -> c_size_t:
    assert_identity_c_abi_layouts()
    var vt = vtable
    var cap = capacities
    var bud = budget
    var cfg = config
    return external_call["effect_identity_create_memory", c_size_t](
        Pointer(to=vt),
        shared_tokio,
        Pointer(to=cap),
        Pointer(to=bud),
        Pointer(to=cfg),
        Pointer(to=out_status),
    )


def ffi_identity_create_from_sql_kernel(
    vtable: CIdentityAllocatorVTable,
    shared_tokio: c_size_t,
    sql_kernel_ptr: c_size_t,
    capacities: CIdentityCapacities,
    budget: CIdentitySegmentBudget,
    config: CIdentityConfig,
    mut out_status: Int32,
) -> c_size_t:
    assert_identity_c_abi_layouts()
    var vt = vtable
    var cap = capacities
    var bud = budget
    var cfg = config
    return external_call["effect_identity_create_from_sql_kernel", c_size_t](
        Pointer(to=vt),
        shared_tokio,
        sql_kernel_ptr,
        Pointer(to=cap),
        Pointer(to=bud),
        Pointer(to=cfg),
        Pointer(to=out_status),
    )


def ffi_identity_sqlx_migration_info(
    mut out_version: Int64,
    mut out_name: CIdentitySlice,
    mut out_up_sql: CIdentitySlice,
) -> Int32:
    return external_call["effect_identity_sqlx_migration_info", Int32](
        Pointer(to=out_version), Pointer(to=out_name), Pointer(to=out_up_sql)
    )


def ffi_identity_destroy(handle: c_size_t):
    external_call["effect_identity_destroy", NoneType](handle)


def ffi_identity_memory_report(
    handle: c_size_t, mut out_report: CIdentityMemoryReport
) -> Int32:
    return external_call["effect_identity_memory_report", Int32](
        handle, Pointer(to=out_report)
    )


# ---------------------------------------------------------------------------
# 3. Opaque Grant Table Operations & KeyRing Revision
# ---------------------------------------------------------------------------


def ffi_identity_grant_release(handle: c_size_t, grant_id: UInt64):
    external_call["effect_identity_grant_release", NoneType](handle, grant_id)


def ffi_identity_grant_active_count(handle: c_size_t) -> c_size_t:
    return external_call["effect_identity_grant_active_count", c_size_t](handle)


def ffi_identity_split_completed_login(
    handle: c_size_t,
    completed_grant_id: UInt64,
    mut out_outcome: CIdentityOpOutcome,
) -> Int32:
    return external_call["effect_identity_split_completed_login", Int32](
        handle, completed_grant_id, Pointer(to=out_outcome)
    )


def ffi_identity_bootstrap_acquire(
    handle: c_size_t, mut out_grant_id: UInt64
) -> Int32:
    return external_call["effect_identity_bootstrap_acquire", Int32](
        handle, Pointer(to=out_grant_id)
    )


def ffi_identity_bootstrap_seal(handle: c_size_t):
    external_call["effect_identity_bootstrap_seal", NoneType](handle)


def ffi_identity_keyring_revision(
    handle: c_size_t, mut out_rev: Array[UInt8, 16]
) -> Int32:
    return external_call["effect_identity_keyring_revision", Int32](
        handle, out_rev.unsafe_ptr()
    )


# ---------------------------------------------------------------------------
# 4. Async Operation Polling, Cancellation & Result Projection
# ---------------------------------------------------------------------------


def ffi_identity_op_poll(
    op: c_size_t, mut out_outcome: CIdentityOpOutcome
) -> Int32:
    return external_call["effect_identity_op_poll", Int32](
        op, Pointer(to=out_outcome)
    )


def ffi_identity_op_cancel(op: c_size_t):
    external_call["effect_identity_op_cancel", NoneType](op)


def ffi_identity_op_destroy(op: c_size_t):
    external_call["effect_identity_op_destroy", NoneType](op)


def ffi_identity_result_field(
    result_handle: c_size_t, index: c_size_t, mut out_slice: CIdentitySlice
) -> Int32:
    return external_call["effect_identity_result_field", Int32](
        result_handle, index, Pointer(to=out_slice)
    )


def ffi_identity_result_destroy(result_handle: c_size_t):
    external_call["effect_identity_result_destroy", NoneType](result_handle)


# ---------------------------------------------------------------------------
# 5. Async Workflow Starters
# ---------------------------------------------------------------------------


def ffi_identity_register_start(
    handle: c_size_t,
    username: CIdentitySlice,
    password: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var u = username
    var p = password
    return external_call["effect_identity_register_start", c_size_t](
        handle,
        Pointer(to=u),
        Pointer(to=p),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_login_start(
    handle: c_size_t,
    username: CIdentitySlice,
    password: CIdentitySlice,
    persistent: UInt8,
    lockout_on_failure: UInt8,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var u = username
    var p = password
    return external_call["effect_identity_login_start", c_size_t](
        handle,
        Pointer(to=u),
        Pointer(to=p),
        persistent,
        lockout_on_failure,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_account_start(
    handle: c_size_t,
    grant_id: UInt64,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_account_start", c_size_t](
        handle, grant_id, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_identity_change_password_start(
    handle: c_size_t,
    recent_grant_id: UInt64,
    current_password: CIdentitySlice,
    new_password: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var cur = current_password
    var nw = new_password
    return external_call["effect_identity_change_password_start", c_size_t](
        handle,
        recent_grant_id,
        Pointer(to=cur),
        Pointer(to=nw),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_remove_password_start(
    handle: c_size_t,
    recent_grant_id: UInt64,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_remove_password_start", c_size_t](
        handle, recent_grant_id, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_identity_password_recovery_token_start(
    handle: c_size_t,
    user_id: Array[UInt8, 16],
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var uid = user_id.copy()
    return external_call[
        "effect_identity_password_recovery_token_start", c_size_t
    ](handle, uid.unsafe_ptr(), wake_ctx, wake_fn, Pointer(to=out_status))


def ffi_identity_recover_password_start(
    handle: c_size_t,
    user_id: Array[UInt8, 16],
    token: CIdentitySlice,
    new_password: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var uid = user_id.copy()
    var tok = token
    var nw = new_password
    return external_call["effect_identity_recover_password_start", c_size_t](
        handle,
        uid.unsafe_ptr(),
        Pointer(to=tok),
        Pointer(to=nw),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_sign_in_cookie_start(
    handle: c_size_t,
    completed_grant_id: UInt64,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_sign_in_cookie_start", c_size_t](
        handle, completed_grant_id, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_identity_authenticate_cookie_start(
    handle: c_size_t,
    headers_ptr: c_size_t,
    header_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_authenticate_cookie_start", c_size_t](
        handle,
        headers_ptr,
        header_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_logout_cookie_start(
    handle: c_size_t,
    grant_id: UInt64,
    headers_ptr: c_size_t,
    header_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_logout_cookie_start", c_size_t](
        handle,
        grant_id,
        headers_ptr,
        header_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_sign_in_bearer_start(
    handle: c_size_t,
    completed_grant_id: UInt64,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_sign_in_bearer_start", c_size_t](
        handle, completed_grant_id, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_identity_refresh_bearer_start(
    handle: c_size_t,
    refresh_token: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var tok = refresh_token
    return external_call["effect_identity_refresh_bearer_start", c_size_t](
        handle, Pointer(to=tok), wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_identity_logout_bearer_start(
    handle: c_size_t,
    grant_id: UInt64,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_logout_bearer_start", c_size_t](
        handle, grant_id, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_identity_authenticate_bearer_start(
    handle: c_size_t,
    access_token: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var tok = access_token
    return external_call["effect_identity_authenticate_bearer_start", c_size_t](
        handle, Pointer(to=tok), wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_identity_store_session_start(
    handle: c_size_t,
    completed_grant_id: UInt64,
    session_id: Array[UInt8, 16],
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var sid = session_id.copy()
    return external_call["effect_identity_store_session_start", c_size_t](
        handle,
        completed_grant_id,
        sid.unsafe_ptr(),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_authenticate_stored_session_start(
    handle: c_size_t,
    owner_id: Array[UInt8, 16],
    session_id: Array[UInt8, 16],
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var oid = owner_id.copy()
    var sid = session_id.copy()
    return external_call[
        "effect_identity_authenticate_stored_session_start", c_size_t
    ](
        handle,
        oid.unsafe_ptr(),
        sid.unsafe_ptr(),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_revoke_session_start(
    handle: c_size_t,
    grant_id: UInt64,
    session_id: Array[UInt8, 16],
    expected_rev: Array[UInt8, 16],
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var sid = session_id.copy()
    var rev = expected_rev.copy()
    return external_call["effect_identity_revoke_session_start", c_size_t](
        handle,
        grant_id,
        sid.unsafe_ptr(),
        rev.unsafe_ptr(),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_issue_antiforgery_start(
    handle: c_size_t,
    headers_ptr: c_size_t,
    header_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_issue_antiforgery_start", c_size_t](
        handle,
        headers_ptr,
        header_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_validate_antiforgery_start(
    handle: c_size_t,
    headers_ptr: c_size_t,
    header_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call[
        "effect_identity_validate_antiforgery_start", c_size_t
    ](
        handle,
        headers_ptr,
        header_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_authorize_once_start(
    handle: c_size_t,
    actor_grant_id: UInt64,
    action: CIdentitySlice,
    resource: CIdentitySlice,
    target_kind: UInt8,
    target_id: Array[UInt8, 16],
    op_kind: UInt8,
    make_scope: UInt8,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var act = action
    var res = resource
    var tid = target_id.copy()
    return external_call["effect_identity_authorize_once_start", c_size_t](
        handle,
        actor_grant_id,
        Pointer(to=act),
        Pointer(to=res),
        target_kind,
        tid.unsafe_ptr(),
        op_kind,
        make_scope,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_authorize_once_recent_start(
    handle: c_size_t,
    recent_grant_id: UInt64,
    action: CIdentitySlice,
    resource: CIdentitySlice,
    target_kind: UInt8,
    target_id: Array[UInt8, 16],
    op_kind: UInt8,
    make_scope: UInt8,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var act = action
    var res = resource
    var tid = target_id.copy()
    return external_call[
        "effect_identity_authorize_once_recent_start", c_size_t
    ](
        handle,
        recent_grant_id,
        Pointer(to=act),
        Pointer(to=res),
        target_kind,
        tid.unsafe_ptr(),
        op_kind,
        make_scope,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_authorize_policy_start(
    handle: c_size_t,
    actor_grant_id: UInt64,
    requirements_ptr: c_size_t,
    requirement_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_authorize_policy_start", c_size_t](
        handle,
        actor_grant_id,
        requirements_ptr,
        requirement_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_bootstrap_apply_start(
    handle: c_size_t,
    bootstrap_grant_id: UInt64,
    plan: CIdentityBootstrapPlan,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var p = plan
    return external_call["effect_identity_bootstrap_apply_start", c_size_t](
        handle,
        bootstrap_grant_id,
        Pointer(to=p),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_create_role_start(
    handle: c_size_t,
    perm_grant_id: UInt64,
    role_name: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var rn = role_name
    return external_call["effect_identity_create_role_start", c_size_t](
        handle,
        perm_grant_id,
        Pointer(to=rn),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_rename_role_start(
    handle: c_size_t,
    role_grant_id: UInt64,
    new_name: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var nn = new_name
    return external_call["effect_identity_rename_role_start", c_size_t](
        handle,
        role_grant_id,
        Pointer(to=nn),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_delete_role_start(
    handle: c_size_t,
    role_grant_id: UInt64,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_delete_role_start", c_size_t](
        handle, role_grant_id, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_identity_mutate_role_claim_start(
    handle: c_size_t,
    role_grant_id: UInt64,
    claim_type: CIdentitySlice,
    claim_value: CIdentitySlice,
    add: UInt8,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var ct = claim_type
    var cv = claim_value
    return external_call["effect_identity_mutate_role_claim_start", c_size_t](
        handle,
        role_grant_id,
        Pointer(to=ct),
        Pointer(to=cv),
        add,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_mutate_account_role_start(
    handle: c_size_t,
    perm_grant_id: UInt64,
    target_user: Array[UInt8, 16],
    role_name: CIdentitySlice,
    add: UInt8,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var tu = target_user.copy()
    var rn = role_name
    return external_call["effect_identity_mutate_account_role_start", c_size_t](
        handle,
        perm_grant_id,
        tu.unsafe_ptr(),
        Pointer(to=rn),
        add,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_mutate_user_claim_start(
    handle: c_size_t,
    perm_grant_id: UInt64,
    target_user: Array[UInt8, 16],
    claim_type: CIdentitySlice,
    claim_value: CIdentitySlice,
    add: UInt8,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var tu = target_user.copy()
    var ct = claim_type
    var cv = claim_value
    return external_call["effect_identity_mutate_user_claim_start", c_size_t](
        handle,
        perm_grant_id,
        tu.unsafe_ptr(),
        Pointer(to=ct),
        Pointer(to=cv),
        add,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_accounts_page_start(
    handle: c_size_t,
    scope_grant_id: UInt64,
    limit: UInt16,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_accounts_page_start", c_size_t](
        handle, scope_grant_id, limit, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_identity_roles_page_start(
    handle: c_size_t,
    scope_grant_id: UInt64,
    limit: UInt16,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_roles_page_start", c_size_t](
        handle, scope_grant_id, limit, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_identity_reset_authenticator_start(
    handle: c_size_t,
    recent_grant_id: UInt64,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_reset_authenticator_start", c_size_t](
        handle, recent_grant_id, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_identity_enable_authenticator_start(
    handle: c_size_t,
    recent_grant_id: UInt64,
    code: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var c = code
    return external_call[
        "effect_identity_enable_authenticator_start", c_size_t
    ](
        handle,
        recent_grant_id,
        Pointer(to=c),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_disable_two_factor_start(
    handle: c_size_t,
    recent_grant_id: UInt64,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_disable_two_factor_start", c_size_t](
        handle, recent_grant_id, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_identity_regenerate_recovery_codes_start(
    handle: c_size_t,
    recent_grant_id: UInt64,
    count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call[
        "effect_identity_regenerate_recovery_codes_start", c_size_t
    ](
        handle,
        recent_grant_id,
        count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_complete_authenticator_start(
    handle: c_size_t,
    pending_grant_id: UInt64,
    code: CIdentitySlice,
    persistent: UInt8,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var c = code
    return external_call[
        "effect_identity_complete_authenticator_start", c_size_t
    ](
        handle,
        pending_grant_id,
        Pointer(to=c),
        persistent,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_complete_recovery_code_start(
    handle: c_size_t,
    pending_grant_id: UInt64,
    recovery_code: CIdentitySlice,
    persistent: UInt8,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var rc = recovery_code
    return external_call[
        "effect_identity_complete_recovery_code_start", c_size_t
    ](
        handle,
        pending_grant_id,
        Pointer(to=rc),
        persistent,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_retain_pending_browser_start(
    handle: c_size_t,
    pending_grant_id: UInt64,
    headers_ptr: c_size_t,
    header_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call[
        "effect_identity_retain_pending_browser_start", c_size_t
    ](
        handle,
        pending_grant_id,
        headers_ptr,
        header_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_resume_pending_browser_start(
    handle: c_size_t,
    headers_ptr: c_size_t,
    header_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call[
        "effect_identity_resume_pending_browser_start", c_size_t
    ](
        handle,
        headers_ptr,
        header_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_begin_passkey_enrollment_start(
    handle: c_size_t,
    recent_grant_id: UInt64,
    origin: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var orig = origin
    return external_call[
        "effect_identity_begin_passkey_enrollment_start", c_size_t
    ](
        handle,
        recent_grant_id,
        Pointer(to=orig),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_enroll_passkey_start(
    handle: c_size_t,
    enrollment_grant_id: UInt64,
    response_json: CIdentitySlice,
    name: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var rj = response_json
    var nm = name
    return external_call["effect_identity_enroll_passkey_start", c_size_t](
        handle,
        enrollment_grant_id,
        Pointer(to=rj),
        Pointer(to=nm),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_passkey_login_options_start(
    handle: c_size_t,
    origin: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var orig = origin
    return external_call[
        "effect_identity_passkey_login_options_start", c_size_t
    ](handle, Pointer(to=orig), wake_ctx, wake_fn, Pointer(to=out_status))


def ffi_identity_passkey_login_start(
    handle: c_size_t,
    response_json: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var rj = response_json
    return external_call["effect_identity_passkey_login_start", c_size_t](
        handle, Pointer(to=rj), wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_identity_remove_passkey_start(
    handle: c_size_t,
    recent_grant_id: UInt64,
    credential_id: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var cid = credential_id
    return external_call["effect_identity_remove_passkey_start", c_size_t](
        handle,
        recent_grant_id,
        Pointer(to=cid),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_verify_external_start(
    handle: c_size_t,
    provider: CIdentitySlice,
    provider_key: CIdentitySlice,
    display_name: CIdentitySlice,
    proof_secret: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var pr = provider
    var pk = provider_key
    var dn = display_name
    var ps = proof_secret
    return external_call["effect_identity_verify_external_start", c_size_t](
        handle,
        Pointer(to=pr),
        Pointer(to=pk),
        Pointer(to=dn),
        Pointer(to=ps),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_external_login_start(
    handle: c_size_t,
    external_grant_id: UInt64,
    persistent: UInt8,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_external_login_start", c_size_t](
        handle,
        external_grant_id,
        persistent,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_link_external_start(
    handle: c_size_t,
    recent_grant_id: UInt64,
    external_grant_id: UInt64,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_link_external_start", c_size_t](
        handle,
        recent_grant_id,
        external_grant_id,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_unlink_external_start(
    handle: c_size_t,
    recent_grant_id: UInt64,
    provider: CIdentitySlice,
    provider_key: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var pr = provider
    var pk = provider_key
    return external_call["effect_identity_unlink_external_start", c_size_t](
        handle,
        recent_grant_id,
        Pointer(to=pr),
        Pointer(to=pk),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_set_email_start(
    handle: c_size_t,
    recent_grant_id: UInt64,
    email: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var em = email
    return external_call["effect_identity_set_email_start", c_size_t](
        handle,
        recent_grant_id,
        Pointer(to=em),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_email_confirmation_token_start(
    handle: c_size_t,
    grant_id: UInt64,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call[
        "effect_identity_email_confirmation_token_start", c_size_t
    ](handle, grant_id, wake_ctx, wake_fn, Pointer(to=out_status))


def ffi_identity_confirm_email_start(
    handle: c_size_t,
    user_id: Array[UInt8, 16],
    token: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var uid = user_id.copy()
    var tok = token
    return external_call["effect_identity_confirm_email_start", c_size_t](
        handle,
        uid.unsafe_ptr(),
        Pointer(to=tok),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_set_phone_number_start(
    handle: c_size_t,
    recent_grant_id: UInt64,
    phone: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var ph = phone
    return external_call["effect_identity_set_phone_number_start", c_size_t](
        handle,
        recent_grant_id,
        Pointer(to=ph),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_update_preferences_start(
    handle: c_size_t,
    grant_id: UInt64,
    key: Array[UInt8, 16],
    expected_rev: Array[UInt8, 16],
    payload: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var k = key.copy()
    var er = expected_rev.copy()
    var pl = payload
    return external_call["effect_identity_update_preferences_start", c_size_t](
        handle,
        grant_id,
        k.unsafe_ptr(),
        er.unsafe_ptr(),
        Pointer(to=pl),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_preferences_start(
    handle: c_size_t,
    grant_id: UInt64,
    key: Array[UInt8, 16],
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var k = key.copy()
    return external_call["effect_identity_preferences_start", c_size_t](
        handle,
        grant_id,
        k.unsafe_ptr(),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_account_snapshot_start(
    handle: c_size_t,
    grant_id: UInt64,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_account_snapshot_start", c_size_t](
        handle, grant_id, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_identity_delete_account_start(
    handle: c_size_t,
    recent_grant_id: UInt64,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_delete_account_start", c_size_t](
        handle, recent_grant_id, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_identity_durable_request_start(
    handle: c_size_t,
    grant_id: UInt64,
    kind: UInt8,
    req_id: Array[UInt8, 16],
    payload: CIdentitySlice,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var rid = req_id.copy()
    var pl = payload
    return external_call["effect_identity_durable_request_start", c_size_t](
        handle,
        grant_id,
        kind,
        rid.unsafe_ptr(),
        Pointer(to=pl),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_personal_data_job_start(
    handle: c_size_t,
    grant_id: UInt64,
    req_id: Array[UInt8, 16],
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var rid = req_id.copy()
    return external_call["effect_identity_personal_data_job_start", c_size_t](
        handle,
        grant_id,
        rid.unsafe_ptr(),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_update_security_stamp_start(
    handle: c_size_t,
    grant_id: UInt64,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call[
        "effect_identity_update_security_stamp_start", c_size_t
    ](handle, grant_id, wake_ctx, wake_fn, Pointer(to=out_status))


def ffi_identity_rotate_keyring_start(
    handle: c_size_t,
    xml: CIdentitySlice,
    expected_rev: Array[UInt8, 16],
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var doc = xml
    var er = expected_rev.copy()
    return external_call["effect_identity_rotate_keyring_start", c_size_t](
        handle,
        Pointer(to=doc),
        er.unsafe_ptr(),
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_identity_reload_keyring_start(
    handle: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CIdentityWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_identity_reload_keyring_start", c_size_t](
        handle, wake_ctx, wake_fn, Pointer(to=out_status)
    )


# ---------------------------------------------------------------------------
# 6. ASGI Extension Hook Installation
# ---------------------------------------------------------------------------


def ffi_identity_install_asgi_hook(
    handle: c_size_t,
    asgi_extensions_ptr: c_size_t,
    hook_config: CIdentityAsgiHookConfig,
) -> Int32:
    assert_identity_c_abi_layouts()
    var cfg = hook_config
    return external_call["effect_identity_install_asgi_hook", Int32](
        handle, asgi_extensions_ptr, Pointer(to=cfg)
    )


# ---------------------------------------------------------------------------
# 7. D19 IdentityEndpoints Semantic Group Demand & Mounting
# ---------------------------------------------------------------------------


def ffi_identity_query_endpoint_demand(
    config: CIdentityEndpointConfig, mut out_demand: CIdentityEndpointDemand
) -> Int32:
    assert_identity_c_abi_layouts()
    var cfg = config
    return external_call["effect_identity_query_endpoint_demand", Int32](
        Pointer(to=cfg), Pointer(to=out_demand)
    )


def ffi_identity_endpoints_create(
    handle: c_size_t,
    vtable: CIdentityAllocatorVTable,
    config: CIdentityEndpointConfig,
    budget: CIdentityEndpointBudget,
    mut out_status: Int32,
) -> c_size_t:
    assert_identity_c_abi_layouts()
    var vt = vtable
    var cfg = config
    var bud = budget
    return external_call["effect_identity_endpoints_create", c_size_t](
        handle,
        Pointer(to=vt),
        Pointer(to=cfg),
        Pointer(to=bud),
        Pointer(to=out_status),
    )


def ffi_identity_endpoints_install_asgi_hook(
    endpoints: c_size_t,
    asgi_extensions_ptr: c_size_t,
) -> Int32:
    return external_call["effect_identity_endpoints_install_asgi_hook", Int32](
        endpoints, asgi_extensions_ptr
    )


def ffi_identity_endpoints_route_count(endpoints: c_size_t) -> c_size_t:
    return external_call["effect_identity_endpoints_route_count", c_size_t](
        endpoints
    )


def ffi_identity_endpoints_destroy(endpoints: c_size_t):
    external_call["effect_identity_endpoints_destroy", NoneType](endpoints)
