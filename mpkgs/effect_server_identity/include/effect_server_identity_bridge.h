#ifndef EFFECT_SERVER_IDENTITY_BRIDGE_H
#define EFFECT_SERVER_IDENTITY_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Shared zero-HTTP Mojo <-> Rust Effect C-ABI primitives (mojo_effect_bridge) */
typedef struct MojoSlice {
    const uint8_t* data;
    size_t len;
} MojoSlice;

typedef uint8_t* (*MojoAllocFn)(void* ctx, size_t size, size_t align, int32_t* out_err);
typedef void (*MojoDeallocFn)(void* ctx, uint8_t* ptr, size_t size, size_t align);
typedef void (*MojoDropCtxFn)(void* ctx);
typedef void (*MojoWakeFn)(void* ctx);

typedef struct MojoAllocatorVTable {
    void* ctx;
    MojoAllocFn allocate;
    MojoDeallocFn deallocate;
    MojoDropCtxFn drop_ctx;
} MojoAllocatorVTable;

typedef struct MojoRegionUsage {
    size_t capacity_bytes;
    size_t active_bytes;
    size_t peak_bytes;
    size_t refusals;
} MojoRegionUsage;

/* Policy & capability bitmasks matching `rust/src/abi.rs` and `effect_server_identity/config.mojo` */
#define IDENTITY_POL_COOKIES       (1u << 0)
#define IDENTITY_POL_BEARER        (1u << 1)
#define IDENTITY_POL_PASSKEYS      (1u << 2)
#define IDENTITY_POL_BROWSER_CSRF  (1u << 3)
#define IDENTITY_POL_MFA           (1u << 4)

#define IDENTITY_CAP_PASSWORD      (1u << 0)
#define IDENTITY_CAP_ADMIN         (1u << 1)
#define IDENTITY_CAP_EXTERNAL      (1u << 2)
#define IDENTITY_CAP_SESSIONS      (1u << 3)
#define IDENTITY_CAP_CONSENT       (1u << 4)
#define IDENTITY_CAP_KEYRING       (1u << 5)
#define IDENTITY_CAP_CONTACT       (1u << 6)
#define IDENTITY_CAP_SNAPSHOTS     (1u << 7)
#define IDENTITY_CAP_REQUESTS      (1u << 8)

/* Cookie SameSite discriminants */
#define IDENTITY_COOKIE_SAMESITE_STRICT 0u
#define IDENTITY_COOKIE_SAMESITE_LAX    1u
#define IDENTITY_COOKIE_SAMESITE_NONE   2u

/* LoginOutcome discriminants */
#define IDENTITY_LOGIN_OUTCOME_NONE      0u
#define IDENTITY_LOGIN_OUTCOME_COMPLETED 1u
#define IDENTITY_LOGIN_OUTCOME_PENDING   2u
#define IDENTITY_LOGIN_OUTCOME_REJECTED  3u

/* CookieAuthentication discriminants */
#define IDENTITY_COOKIE_AUTH_MISSING       0u
#define IDENTITY_COOKIE_AUTH_AUTHENTICATED 1u
#define IDENTITY_COOKIE_AUTH_REJECTED      2u

/* Permission target kind discriminants */
#define IDENTITY_PERM_TARGET_ACCOUNT     0u
#define IDENTITY_PERM_TARGET_ROLE        1u
#define IDENTITY_PERM_TARGET_ACCOUNTS    2u
#define IDENTITY_PERM_TARGET_ROLES       3u
#define IDENTITY_PERM_TARGET_APPLICATION 4u

/* Permission operation kind discriminants */
#define IDENTITY_PERM_OP_ACCOUNTS_READ     0u
#define IDENTITY_PERM_OP_ACCOUNT_MUTATION  1u
#define IDENTITY_PERM_OP_MEMBERSHIP_ADD    2u
#define IDENTITY_PERM_OP_MEMBERSHIP_REMOVE 3u
#define IDENTITY_PERM_OP_ROLES_READ        4u
#define IDENTITY_PERM_OP_ROLE_CREATE       5u
#define IDENTITY_PERM_OP_ROLE_RENAME       6u
#define IDENTITY_PERM_OP_ROLE_DELETE       7u
#define IDENTITY_PERM_OP_ROLE_CLAIM_ADD    8u
#define IDENTITY_PERM_OP_ROLE_CLAIM_REMOVE 9u
#define IDENTITY_PERM_OP_APPLICATION       10u

/* HTTP method bitmask flags for IdentityProtectedRoute.method_mask (0 = any method) */
#define IDENTITY_METHOD_ANY      0u
#define IDENTITY_METHOD_GET      (1u << 0)
#define IDENTITY_METHOD_HEAD     (1u << 1)
#define IDENTITY_METHOD_POST     (1u << 2)
#define IDENTITY_METHOD_PUT      (1u << 3)
#define IDENTITY_METHOD_PATCH    (1u << 4)
#define IDENTITY_METHOD_DELETE   (1u << 5)
#define IDENTITY_METHOD_OPTIONS  (1u << 6)

/* Route matching modes for IdentityProtectedRoute.match_mode */
#define IDENTITY_MATCH_PREFIX    0u
#define IDENTITY_MATCH_EXACT     1u
#define IDENTITY_MATCH_ROUTE_ID  2u

/* RoleClaimAuthorizationPolicy requirement kinds for IdentityAuthRequirement.kind */
#define IDENTITY_AUTH_REQ_AUTHENTICATED    0u
#define IDENTITY_AUTH_REQ_ROLE             1u
#define IDENTITY_AUTH_REQ_CLAIM            2u
#define IDENTITY_AUTH_REQ_CLAIM_TYPE       3u
#define IDENTITY_AUTH_REQ_PERMISSION       4u
#define IDENTITY_AUTH_REQ_ROUTE_PERMISSION 5u

/* D19 EndpointGroup bitmask flags for IdentityEndpointConfig.enabled_groups */
#define IDENTITY_ENDPOINT_GROUP_REGISTRATION  (1u << 0)
#define IDENTITY_ENDPOINT_GROUP_LOGIN         (1u << 1)
#define IDENTITY_ENDPOINT_GROUP_RECOVERY      (1u << 2)
#define IDENTITY_ENDPOINT_GROUP_AUTHENTICATOR (1u << 3)
#define IDENTITY_ENDPOINT_GROUP_PASSKEYS      (1u << 4)
#define IDENTITY_ENDPOINT_GROUP_EXTERNAL      (1u << 5)
#define IDENTITY_ENDPOINT_GROUP_MANAGEMENT    (1u << 6)
#define IDENTITY_ENDPOINT_GROUP_LOGOUT        (1u << 7)
#define IDENTITY_ENDPOINT_GROUP_REFRESH       (1u << 8)
#define IDENTITY_ENDPOINT_GROUP_ANTIFORGERY   (1u << 9)
#define IDENTITY_ENDPOINT_GROUP_ALL           0x3FFu

/* Stable C-ABI status codes matching `IdentityStatus` in `rust/src/abi.rs` */
typedef enum IdentityStatus {
    IDENTITY_OK = 0,
    IDENTITY_PENDING = 1,
    IDENTITY_ERR_INVALID = 2,
    IDENTITY_ERR_CONFIGURATION = 3,
    IDENTITY_ERR_ADMISSION_FULL = 4,
    IDENTITY_ERR_ADMISSION_CLOSED = 5,
    IDENTITY_ERR_MEMORY_NO_SLOT = 6,
    IDENTITY_ERR_MEMORY_TOO_LARGE = 7,
    IDENTITY_ERR_MEMORY_BUDGET = 8,
    IDENTITY_ERR_MEMORY_CLOSED = 9,
    IDENTITY_ERR_MEMORY_BUSY = 10,
    IDENTITY_ERR_MISSING_CAPABILITY = 11,
    IDENTITY_ERR_MISSING_POLICY = 12,
    IDENTITY_ERR_WRONG_CONFIGURATION = 13,
    IDENTITY_ERR_UNAUTHORIZED = 14,
    IDENTITY_ERR_STALE_GRANT = 15,
    IDENTITY_ERR_NATIVE_REJECTED = 16,
    IDENTITY_ERR_STORE_FAILED = 17,
    IDENTITY_ERR_SQL_FAILED = 18,
    IDENTITY_ERR_POLICY_REJECTED = 19,
    IDENTITY_ERR_RECORD_FAILED = 20,
    IDENTITY_ERR_RECORD_BOUND = 21,
    IDENTITY_ERR_RECORD_CONFLICT = 22,
    IDENTITY_ERR_INPUT_FAILED = 23,
    IDENTITY_ERR_BEARER_FAILED = 24,
    IDENTITY_ERR_TICKET_FAILED = 25,
    IDENTITY_ERR_TOKEN_FAILED = 26,
    IDENTITY_ERR_UNSUPPORTED_FEATURE = 27,
    IDENTITY_ERR_CANCELLED = 28,
    IDENTITY_ERR_DEFECT = 29
} IdentityStatus;

typedef struct IdentityBridgeHandle IdentityBridgeHandle;
typedef struct IdentityOpHandle IdentityOpHandle;
typedef struct IdentityEndpointsHandle IdentityEndpointsHandle;
typedef struct SharedTokioHandle SharedTokioHandle;

typedef struct IdentityCapacities {
    uint32_t workflow_admission;
    uint32_t password_workers;
    uint32_t password_managers;
    uint32_t max_blocking_threads;
    uint32_t invocations;
    uint32_t security_records_per_invocation;
    uint32_t security_record_bytes;
    uint32_t record_operations;
    uint32_t record_bytes;
    uint32_t challenge_capacity;
    uint32_t scope_payload_bytes;
    uint32_t result_text_bytes;
    uint32_t grants_per_admitted_lane;
} IdentityCapacities;

typedef struct IdentitySegmentBudget {
    size_t total_segment_bytes;
    size_t alignment;
    size_t meta_bytes;
    size_t admission_bytes;
    size_t crypto_bytes;
    size_t invocations_bytes;
    size_t security_records_bytes;
    size_t records_bytes;
} IdentitySegmentBudget;

typedef struct IdentityDemand {
    size_t required_alignment;
    size_t min_total_segment_bytes;
    size_t min_meta_bytes;
    size_t min_admission_bytes;
    size_t min_crypto_bytes;
    size_t min_invocations_bytes;
    size_t min_security_records_bytes;
    size_t min_records_bytes;
} IdentityDemand;

typedef struct IdentityMemoryReport {
    size_t committed_bytes;
    size_t root_control_bytes;
    size_t partition_storage_bytes;
    MojoRegionUsage meta;
    MojoRegionUsage admission;
    MojoRegionUsage crypto;
    MojoRegionUsage invocations;
    MojoRegionUsage security_records;
    MojoRegionUsage records;
} IdentityMemoryReport;

typedef struct IdentityAdminPolicyRule {
    uint8_t op_kind;
    uint8_t req_kind;
    uint8_t require_recent;
    uint8_t pad[5];
    MojoSlice primary;
    MojoSlice secondary;
} IdentityAdminPolicyRule;

typedef struct IdentityBootstrapRoleClaim {
    MojoSlice role_name;
    MojoSlice claim_type;
    MojoSlice claim_value;
} IdentityBootstrapRoleClaim;

typedef struct IdentityBootstrapAccount {
    MojoSlice username;
    MojoSlice password;
    MojoSlice roles_csv;
} IdentityBootstrapAccount;

typedef struct IdentityBootstrapPlan {
    const MojoSlice* roles_ptr;
    size_t roles_len;
    const IdentityBootstrapRoleClaim* role_claims_ptr;
    size_t role_claims_len;
    const IdentityBootstrapAccount* accounts_ptr;
    size_t accounts_len;
} IdentityBootstrapPlan;

typedef struct IdentityConfig {
    int64_t self_lifetime_secs;
    int64_t recent_lifetime_secs;
    uint64_t session_lifetime_secs;
    uint64_t bearer_lifetime_secs;
    size_t cookie_header_limit_bytes;
    size_t bearer_header_limit_bytes;
    uint32_t password_hash_iterations;
    uint32_t enabled_policies;
    uint32_t enabled_capabilities;
    uint8_t cookie_same_site;
    uint8_t cookie_secure;
    uint8_t cookie_http_only;
    uint8_t cookie_allow_refresh;
    MojoSlice auth_scheme;
    MojoSlice cookie_name;
    MojoSlice cookie_path;
    MojoSlice trusted_origin;
    MojoSlice initial_keyring_xml;
    MojoSlice passkey_rp_id;
    MojoSlice passkey_rp_name;
    MojoSlice passkey_origin;
    MojoSlice external_shared_secret;
    MojoSlice key_repo_owner;
    MojoSlice default_registration_roles;
    const IdentityAdminPolicyRule* admin_policies_ptr;
    size_t admin_policies_len;
} IdentityConfig;

typedef struct IdentityOpOutcome {
    int32_t status;
    uint16_t http_status;
    uint8_t outcome_kind;
    uint8_t bool_val;
    uint64_t primary_grant_id;
    uint64_t secondary_grant_id;
    uint64_t tertiary_grant_id;
    uint8_t user_id[16];
    uint8_t record_id[16];
    void* result_handle;
    uint64_t aux_u64;
} IdentityOpOutcome;

typedef struct IdentityAuthRequirement {
    uint8_t kind;
    uint8_t pad[7];
    MojoSlice primary;
    MojoSlice secondary;
} IdentityAuthRequirement;

typedef struct IdentityProtectedRoute {
    MojoSlice path_prefix;
    MojoSlice required_role;
    MojoSlice required_permission;
    const IdentityAuthRequirement* requirements_ptr;
    size_t requirements_len;
    uint32_t route_id;
    uint16_t method_mask;
    uint8_t require_auth;
    uint8_t require_csrf;
    uint8_t match_mode;
    uint8_t allow_anonymous;
    uint8_t pad[6];
} IdentityProtectedRoute;

typedef struct IdentityEndpointConfig {
    MojoSlice route_prefix;
    size_t max_body_bytes;
    uint32_t enabled_groups;
    uint32_t concurrent_requests;
} IdentityEndpointConfig;

typedef struct IdentityEndpointBudget {
    size_t total_bytes;
    size_t alignment;
} IdentityEndpointBudget;

typedef struct IdentityEndpointDemand {
    size_t required_alignment;
    size_t min_total_bytes;
    size_t mounted_route_count;
    size_t recipe_frame_count;
    size_t recipe_frame_bytes;
    size_t recipe_frame_align;
    size_t work_frame_count;
    size_t work_frame_bytes;
    size_t work_frame_align;
    size_t cleanup_frame_count;
    size_t cleanup_frame_bytes;
    size_t cleanup_frame_align;
    size_t detached_cancellations;
} IdentityEndpointDemand;

typedef struct IdentityAsgiHookConfig {
    uint8_t enable_cookie_auth;
    uint8_t enable_bearer_auth;
    uint8_t enforce_global_csrf_on_unsafe;
    uint8_t pad[5];
    const IdentityProtectedRoute* routes;
    size_t route_count;
} IdentityAsgiHookConfig;

typedef struct IdentityHeaderPair {
    MojoSlice name;
    MojoSlice value;
} IdentityHeaderPair;

/* 1. Demand & Volatile Zeroing */
int32_t effect_identity_query_demand(
    const IdentityCapacities* capacities,
    IdentityDemand* out_demand
);
void effect_identity_zeroize_bytes(uint8_t* ptr, size_t len);

/* 2. Lifecycle, SQLx Migration Info & Memory Telemetry */
IdentityBridgeHandle* effect_identity_create_memory(
    const MojoAllocatorVTable* vtable,
    const SharedTokioHandle* shared_tokio,
    const IdentityCapacities* capacities,
    const IdentitySegmentBudget* budget,
    const IdentityConfig* config,
    int32_t* out_status
);
IdentityBridgeHandle* effect_identity_create_from_sql_kernel(
    const MojoAllocatorVTable* vtable,
    const SharedTokioHandle* shared_tokio,
    const void* sql_kernel_ptr,
    const IdentityCapacities* capacities,
    const IdentitySegmentBudget* budget,
    const IdentityConfig* config,
    int32_t* out_status
);
int32_t effect_identity_sqlx_migration_info(
    int64_t* out_version,
    MojoSlice* out_name,
    MojoSlice* out_up_sql
);
void effect_identity_destroy(IdentityBridgeHandle* handle);
int32_t effect_identity_memory_report(
    const IdentityBridgeHandle* handle,
    IdentityMemoryReport* out_report
);

/* 3. Opaque Grant Table Operations & KeyRing Revision */
void effect_identity_grant_release(const IdentityBridgeHandle* handle, uint64_t grant_id);
size_t effect_identity_grant_active_count(const IdentityBridgeHandle* handle);
int32_t effect_identity_split_completed_login(
    const IdentityBridgeHandle* handle,
    uint64_t completed_grant_id,
    IdentityOpOutcome* out_outcome
);
int32_t effect_identity_bootstrap_acquire(
    const IdentityBridgeHandle* handle,
    uint64_t* out_grant_id
);
void effect_identity_bootstrap_seal(const IdentityBridgeHandle* handle);
int32_t effect_identity_keyring_revision(
    const IdentityBridgeHandle* handle,
    uint8_t* out_revision_16
);

/* 4. Async Operation Polling, Cancellation & Result Projection */
int32_t effect_identity_op_poll(
    const IdentityOpHandle* op,
    IdentityOpOutcome* out_outcome
);
void effect_identity_op_cancel(const IdentityOpHandle* op);
void effect_identity_op_destroy(IdentityOpHandle* op);
int32_t effect_identity_result_field(
    const void* result_handle,
    size_t index,
    MojoSlice* out_slice
);
void effect_identity_result_destroy(void* result_handle);

/* 5. Async Workflow Starters */
IdentityOpHandle* effect_identity_register_start(
    const IdentityBridgeHandle* handle,
    const MojoSlice* username,
    const MojoSlice* password,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_login_start(
    const IdentityBridgeHandle* handle,
    const MojoSlice* username,
    const MojoSlice* password,
    uint8_t persistent,
    uint8_t lockout_on_failure,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_account_start(
    const IdentityBridgeHandle* handle,
    uint64_t grant_id,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_change_password_start(
    const IdentityBridgeHandle* handle,
    uint64_t recent_grant_id,
    const MojoSlice* current_password,
    const MojoSlice* new_password,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_remove_password_start(
    const IdentityBridgeHandle* handle,
    uint64_t recent_grant_id,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_password_recovery_token_start(
    const IdentityBridgeHandle* handle,
    const uint8_t* user_id_16,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_recover_password_start(
    const IdentityBridgeHandle* handle,
    const uint8_t* user_id_16,
    const MojoSlice* token,
    const MojoSlice* new_password,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_sign_in_cookie_start(
    const IdentityBridgeHandle* handle,
    uint64_t completed_grant_id,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_authenticate_cookie_start(
    const IdentityBridgeHandle* handle,
    const IdentityHeaderPair* headers,
    size_t header_count,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_logout_cookie_start(
    const IdentityBridgeHandle* handle,
    uint64_t grant_id,
    const IdentityHeaderPair* headers,
    size_t header_count,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_sign_in_bearer_start(
    const IdentityBridgeHandle* handle,
    uint64_t completed_grant_id,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_refresh_bearer_start(
    const IdentityBridgeHandle* handle,
    const MojoSlice* refresh_token,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_logout_bearer_start(
    const IdentityBridgeHandle* handle,
    uint64_t grant_id,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_authenticate_bearer_start(
    const IdentityBridgeHandle* handle,
    const MojoSlice* access_token,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_store_session_start(
    const IdentityBridgeHandle* handle,
    uint64_t completed_grant_id,
    const uint8_t* session_id_16,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_authenticate_stored_session_start(
    const IdentityBridgeHandle* handle,
    const uint8_t* owner_id_16,
    const uint8_t* session_id_16,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_revoke_session_start(
    const IdentityBridgeHandle* handle,
    uint64_t grant_id,
    const uint8_t* session_id_16,
    const uint8_t* expected_rev_16,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_issue_antiforgery_start(
    const IdentityBridgeHandle* handle,
    const IdentityHeaderPair* headers,
    size_t header_count,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_validate_antiforgery_start(
    const IdentityBridgeHandle* handle,
    const IdentityHeaderPair* headers,
    size_t header_count,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_authorize_once_start(
    const IdentityBridgeHandle* handle,
    uint64_t actor_grant_id,
    const MojoSlice* action,
    const MojoSlice* resource,
    uint8_t target_kind,
    const uint8_t* target_id_16,
    uint8_t op_kind,
    uint8_t make_scope,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_authorize_once_recent_start(
    const IdentityBridgeHandle* handle,
    uint64_t recent_grant_id,
    const MojoSlice* action,
    const MojoSlice* resource,
    uint8_t target_kind,
    const uint8_t* target_id_16,
    uint8_t op_kind,
    uint8_t make_scope,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_authorize_policy_start(
    const IdentityBridgeHandle* handle,
    uint64_t actor_grant_id,
    const IdentityAuthRequirement* requirements,
    size_t requirement_count,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_bootstrap_apply_start(
    const IdentityBridgeHandle* handle,
    uint64_t bootstrap_grant_id,
    const IdentityBootstrapPlan* plan,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_create_role_start(
    const IdentityBridgeHandle* handle,
    uint64_t perm_grant_id,
    const MojoSlice* role_name,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_rename_role_start(
    const IdentityBridgeHandle* handle,
    uint64_t role_grant_id,
    const MojoSlice* new_name,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_delete_role_start(
    const IdentityBridgeHandle* handle,
    uint64_t role_grant_id,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_mutate_role_claim_start(
    const IdentityBridgeHandle* handle,
    uint64_t role_grant_id,
    const MojoSlice* claim_type,
    const MojoSlice* claim_value,
    uint8_t add,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_mutate_account_role_start(
    const IdentityBridgeHandle* handle,
    uint64_t perm_grant_id,
    const uint8_t* target_user_16,
    const MojoSlice* role_name,
    uint8_t add,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_mutate_user_claim_start(
    const IdentityBridgeHandle* handle,
    uint64_t perm_grant_id,
    const uint8_t* target_user_16,
    const MojoSlice* claim_type,
    const MojoSlice* claim_value,
    uint8_t add,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_accounts_page_start(
    const IdentityBridgeHandle* handle,
    uint64_t scope_grant_id,
    uint16_t limit,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_roles_page_start(
    const IdentityBridgeHandle* handle,
    uint64_t scope_grant_id,
    uint16_t limit,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_reset_authenticator_start(
    const IdentityBridgeHandle* handle,
    uint64_t recent_grant_id,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_enable_authenticator_start(
    const IdentityBridgeHandle* handle,
    uint64_t recent_grant_id,
    const MojoSlice* code,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_disable_two_factor_start(
    const IdentityBridgeHandle* handle,
    uint64_t recent_grant_id,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_regenerate_recovery_codes_start(
    const IdentityBridgeHandle* handle,
    uint64_t recent_grant_id,
    size_t count,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_complete_authenticator_start(
    const IdentityBridgeHandle* handle,
    uint64_t pending_grant_id,
    const MojoSlice* code,
    uint8_t persistent,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_complete_recovery_code_start(
    const IdentityBridgeHandle* handle,
    uint64_t pending_grant_id,
    const MojoSlice* recovery_code,
    uint8_t persistent,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_retain_pending_browser_start(
    const IdentityBridgeHandle* handle,
    uint64_t pending_grant_id,
    const IdentityHeaderPair* headers,
    size_t header_count,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_resume_pending_browser_start(
    const IdentityBridgeHandle* handle,
    const IdentityHeaderPair* headers,
    size_t header_count,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_begin_passkey_enrollment_start(
    const IdentityBridgeHandle* handle,
    uint64_t recent_grant_id,
    const MojoSlice* origin,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_enroll_passkey_start(
    const IdentityBridgeHandle* handle,
    uint64_t enrollment_grant_id,
    const MojoSlice* response_json,
    const MojoSlice* name,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_passkey_login_options_start(
    const IdentityBridgeHandle* handle,
    const MojoSlice* origin,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_passkey_login_start(
    const IdentityBridgeHandle* handle,
    const MojoSlice* response_json,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_remove_passkey_start(
    const IdentityBridgeHandle* handle,
    uint64_t recent_grant_id,
    const MojoSlice* credential_id,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_verify_external_start(
    const IdentityBridgeHandle* handle,
    const MojoSlice* provider,
    const MojoSlice* provider_key,
    const MojoSlice* display_name,
    const MojoSlice* proof_secret,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_external_login_start(
    const IdentityBridgeHandle* handle,
    uint64_t external_grant_id,
    uint8_t persistent,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_link_external_start(
    const IdentityBridgeHandle* handle,
    uint64_t recent_grant_id,
    uint64_t external_grant_id,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_unlink_external_start(
    const IdentityBridgeHandle* handle,
    uint64_t recent_grant_id,
    const MojoSlice* provider,
    const MojoSlice* provider_key,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_set_email_start(
    const IdentityBridgeHandle* handle,
    uint64_t recent_grant_id,
    const MojoSlice* email,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_email_confirmation_token_start(
    const IdentityBridgeHandle* handle,
    uint64_t grant_id,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_confirm_email_start(
    const IdentityBridgeHandle* handle,
    const uint8_t* user_id_16,
    const MojoSlice* token,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_set_phone_number_start(
    const IdentityBridgeHandle* handle,
    uint64_t recent_grant_id,
    const MojoSlice* phone,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_update_preferences_start(
    const IdentityBridgeHandle* handle,
    uint64_t grant_id,
    const uint8_t* key_16,
    const uint8_t* expected_rev_16,
    const MojoSlice* payload,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_preferences_start(
    const IdentityBridgeHandle* handle,
    uint64_t grant_id,
    const uint8_t* key_16,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_account_snapshot_start(
    const IdentityBridgeHandle* handle,
    uint64_t grant_id,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_delete_account_start(
    const IdentityBridgeHandle* handle,
    uint64_t recent_grant_id,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_durable_request_start(
    const IdentityBridgeHandle* handle,
    uint64_t grant_id,
    uint8_t kind,
    const uint8_t* req_id_16,
    const MojoSlice* payload,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_personal_data_job_start(
    const IdentityBridgeHandle* handle,
    uint64_t grant_id,
    const uint8_t* req_id_16,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_update_security_stamp_start(
    const IdentityBridgeHandle* handle,
    uint64_t grant_id,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_rotate_keyring_start(
    const IdentityBridgeHandle* handle,
    const MojoSlice* xml,
    const uint8_t* expected_rev_16,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);
IdentityOpHandle* effect_identity_reload_keyring_start(
    const IdentityBridgeHandle* handle,
    void* wake_ctx,
    MojoWakeFn wake_fn,
    int32_t* out_status
);

/* 6. ASGI Extension Hook Installation */
int32_t effect_identity_install_asgi_hook(
    const IdentityBridgeHandle* handle,
    void* asgi_extensions_ptr,
    const IdentityAsgiHookConfig* hook_config
);

/* 7. D19 IdentityEndpoints Semantic Group Demand & Mounting */
int32_t effect_identity_query_endpoint_demand(
    const IdentityEndpointConfig* config,
    IdentityEndpointDemand* out_demand
);
IdentityEndpointsHandle* effect_identity_endpoints_create(
    const IdentityBridgeHandle* handle,
    const MojoAllocatorVTable* vtable,
    const IdentityEndpointConfig* config,
    const IdentityEndpointBudget* budget,
    int32_t* out_status
);
int32_t effect_identity_endpoints_install_asgi_hook(
    const IdentityEndpointsHandle* endpoints,
    void* asgi_extensions_ptr
);
size_t effect_identity_endpoints_route_count(
    const IdentityEndpointsHandle* endpoints
);
void effect_identity_endpoints_destroy(IdentityEndpointsHandle* endpoints);

#ifdef __cplusplus
}
#endif

#endif /* EFFECT_SERVER_IDENTITY_BRIDGE_H */
