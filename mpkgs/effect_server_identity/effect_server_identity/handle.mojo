"""Policy- and capability-gated `IdentityHandle[Caps, Policies]` returning lazy `Effect[A, IdentityError, R]`.

All compile-time policy & capability gates are enforced via `comptime assert` on `Self.Caps` /
`Self.Policies`, and sensitive operations take affine move-only `var grant: RecentSelfGrant`
(refusing regular `SelfGrant` and compile-time replay). Every async operation runs non-blockingly
on the injected `SharedTokioRuntime` via `PendingOperation` + `ReturnWaker` (0% idle CPU).
"""

from std.ffi import c_size_t
from effect import (
    Defect,
    Effect,
    EffectConstruction,
    FailureReason,
    HasMemory,
    MemoryError,
    Outcome,
    PendingOperation,
    PreparedMemory,
    PreparedValues,
    Refusal,
    RegionAllocator,
    RunContext,
    SharedSlot,
)
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import SharedTokioRuntime
from .config import (
    AdminPolicyMap,
    AuthRequirement,
    BootstrapPlan,
    CAP_ADMIN,
    CAP_CONSENT,
    CAP_CONTACT,
    CAP_EXTERNAL,
    CAP_KEYRING,
    CAP_PASSWORD,
    CAP_REQUESTS,
    CAP_SESSIONS,
    CAP_SNAPSHOTS,
    DURABLE_REQUEST_DELIVERY,
    DURABLE_REQUEST_NOTIFICATION,
    DURABLE_REQUEST_PERSONAL_DATA_JOB,
    IdentityCapacity,
    IdentitySegmentBudget,
    IdentityServiceConfig,
    PERM_TARGET_ROLE,
    POL_BEARER,
    POL_BROWSER_CSRF,
    POL_COOKIES,
    POL_MFA,
    POL_PASSKEYS,
    validate_identity_capacities,
)
from .errors import IdentityError
from .ffi import (
    CIdentityAdminPolicyRule,
    CIdentityAllocatorVTable,
    CIdentityAuthRequirement,
    CIdentityBootstrapAccount,
    CIdentityBootstrapPlan,
    CIdentityBootstrapRoleClaim,
    CIdentityCapacities,
    CIdentityConfig,
    CIdentityHeaderPair,
    CIdentityMemoryReport,
    CIdentityOpOutcome,
    CIdentitySegmentBudget,
    CIdentitySlice,
    COOKIE_AUTH_AUTHENTICATED,
    COOKIE_AUTH_REJECTED,
    IDENTITY_ERR_DEFECT,
    IDENTITY_OK,
    IDENTITY_PENDING,
    LOGIN_OUTCOME_COMPLETED,
    LOGIN_OUTCOME_PENDING,
    ffi_identity_account_snapshot_start,
    ffi_identity_account_start,
    ffi_identity_accounts_page_start,
    ffi_identity_authenticate_bearer_start,
    ffi_identity_authenticate_cookie_start,
    ffi_identity_authenticate_stored_session_start,
    ffi_identity_authorize_once_recent_start,
    ffi_identity_authorize_once_start,
    ffi_identity_authorize_policy_start,
    ffi_identity_begin_passkey_enrollment_start,
    ffi_identity_bootstrap_acquire,
    ffi_identity_bootstrap_apply_start,
    ffi_identity_bootstrap_seal,
    ffi_identity_change_password_start,
    ffi_identity_complete_authenticator_start,
    ffi_identity_complete_recovery_code_start,
    ffi_identity_confirm_email_start,
    ffi_identity_create_from_sql_kernel,
    ffi_identity_create_memory,
    ffi_identity_create_role_start,
    ffi_identity_delete_account_start,
    ffi_identity_delete_role_start,
    ffi_identity_destroy,
    ffi_identity_disable_two_factor_start,
    ffi_identity_durable_request_start,
    ffi_identity_email_confirmation_token_start,
    ffi_identity_enable_authenticator_start,
    ffi_identity_enroll_passkey_start,
    ffi_identity_external_login_start,
    ffi_identity_grant_active_count,
    ffi_identity_grant_release,
    ffi_identity_issue_antiforgery_start,
    ffi_identity_keyring_revision,
    ffi_identity_link_external_start,
    ffi_identity_login_start,
    ffi_identity_logout_bearer_start,
    ffi_identity_logout_cookie_start,
    ffi_identity_memory_report,
    ffi_identity_mutate_account_role_start,
    ffi_identity_mutate_role_claim_start,
    ffi_identity_mutate_user_claim_start,
    ffi_identity_op_cancel,
    ffi_identity_op_destroy,
    ffi_identity_op_poll,
    ffi_identity_passkey_login_options_start,
    ffi_identity_passkey_login_start,
    ffi_identity_password_recovery_token_start,
    ffi_identity_personal_data_job_start,
    ffi_identity_preferences_start,
    ffi_identity_recover_password_start,
    ffi_identity_refresh_bearer_start,
    ffi_identity_regenerate_recovery_codes_start,
    ffi_identity_register_start,
    ffi_identity_reload_keyring_start,
    ffi_identity_remove_passkey_start,
    ffi_identity_remove_password_start,
    ffi_identity_rename_role_start,
    ffi_identity_reset_authenticator_start,
    ffi_identity_resume_pending_browser_start,
    ffi_identity_retain_pending_browser_start,
    ffi_identity_revoke_session_start,
    ffi_identity_roles_page_start,
    ffi_identity_rotate_keyring_start,
    ffi_identity_set_email_start,
    ffi_identity_set_phone_number_start,
    ffi_identity_sign_in_bearer_start,
    ffi_identity_sign_in_cookie_start,
    ffi_identity_split_completed_login,
    ffi_identity_store_session_start,
    ffi_identity_unlink_external_start,
    ffi_identity_update_preferences_start,
    ffi_identity_update_security_stamp_start,
    ffi_identity_validate_antiforgery_start,
    ffi_identity_verify_external_start,
)
from .grants import (
    AccountSummary,
    AntiforgeryBundle,
    BearerTokens,
    CompletedLogin,
    CookieAuthResult,
    CookieSignInResult,
    EnrollmentGrant,
    IdentityBootstrapHandle,
    LoginResult,
    PageListing,
    PendingLoginGrant,
    PermissionGrant,
    PreferenceDocument,
    RecentSelfGrant,
    RegisteredAccount,
    RoleGrant,
    RoleView,
    ScopeGrant,
    SelfGrant,
    SplitGrants,
    StoredSessionResult,
    Uuid16,
    VerifiedExternalGrant,
    _destroy_result,
    _read_result_field_bytes,
    _read_result_field_secret,
    _read_result_field_string,
)
from .memory import (
    IdentityMemorySnapshot,
    _IdentityWakeBox,
    _wake_identity_from_rust,
    export_identity_region_allocator,
    pin_in_memory,
    pinned_ptr,
    unpin_and_drop,
)
from .secret import SecretBytes


struct HttpHeader(Copyable, Movable, UnsafeAuditedCapture):
    """Owned HTTP header name/value pair passed into cookie or antiforgery workflows.
    """

    var name: String
    var value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var name: String, var value: String):
        self.name = name^
        self.value = value^

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.value = copy.value.copy()

    @staticmethod
    def pair(name: StaticString, value: String) -> Self:
        return Self(String(name), value.copy())


# ---------------------------------------------------------------------------
# Internal Owner & Async Op Dispatch
# ---------------------------------------------------------------------------

comptime _ID_OP_REGISTER = UInt8(1)
comptime _ID_OP_LOGIN = UInt8(2)
comptime _ID_OP_ACCOUNT = UInt8(3)
comptime _ID_OP_CHANGE_PASSWORD = UInt8(4)
comptime _ID_OP_REMOVE_PASSWORD = UInt8(5)
comptime _ID_OP_PASSWORD_RECOVERY_TOKEN = UInt8(6)
comptime _ID_OP_RECOVER_PASSWORD = UInt8(7)
comptime _ID_OP_SIGN_IN_COOKIE = UInt8(8)
comptime _ID_OP_AUTH_COOKIE = UInt8(9)
comptime _ID_OP_LOGOUT_COOKIE = UInt8(10)
comptime _ID_OP_SIGN_IN_BEARER = UInt8(11)
comptime _ID_OP_REFRESH_BEARER = UInt8(12)
comptime _ID_OP_LOGOUT_BEARER = UInt8(13)
comptime _ID_OP_AUTH_BEARER = UInt8(14)
comptime _ID_OP_STORE_SESSION = UInt8(15)
comptime _ID_OP_AUTH_STORED_SESSION = UInt8(16)
comptime _ID_OP_REVOKE_SESSION = UInt8(17)
comptime _ID_OP_ISSUE_ANTIFORGERY = UInt8(18)
comptime _ID_OP_VALIDATE_ANTIFORGERY = UInt8(19)
comptime _ID_OP_AUTHORIZE_ONCE = UInt8(20)
comptime _ID_OP_CREATE_ROLE = UInt8(21)
comptime _ID_OP_RENAME_ROLE = UInt8(22)
comptime _ID_OP_DELETE_ROLE = UInt8(23)
comptime _ID_OP_MUTATE_ROLE_CLAIM = UInt8(24)
comptime _ID_OP_MUTATE_ACCOUNT_ROLE = UInt8(25)
comptime _ID_OP_MUTATE_USER_CLAIM = UInt8(26)
comptime _ID_OP_ACCOUNTS_PAGE = UInt8(27)
comptime _ID_OP_ROLES_PAGE = UInt8(28)
comptime _ID_OP_RESET_AUTHENTICATOR = UInt8(29)
comptime _ID_OP_ENABLE_AUTHENTICATOR = UInt8(30)
comptime _ID_OP_DISABLE_TWO_FACTOR = UInt8(31)
comptime _ID_OP_REGEN_RECOVERY_CODES = UInt8(32)
comptime _ID_OP_COMPLETE_AUTHENTICATOR = UInt8(33)
comptime _ID_OP_COMPLETE_RECOVERY_CODE = UInt8(34)
comptime _ID_OP_RETAIN_PENDING_BROWSER = UInt8(35)
comptime _ID_OP_RESUME_PENDING_BROWSER = UInt8(36)
comptime _ID_OP_BEGIN_PASSKEY_ENROLL = UInt8(37)
comptime _ID_OP_ENROLL_PASSKEY = UInt8(38)
comptime _ID_OP_PASSKEY_LOGIN_OPTS = UInt8(39)
comptime _ID_OP_PASSKEY_LOGIN = UInt8(40)
comptime _ID_OP_REMOVE_PASSKEY = UInt8(41)
comptime _ID_OP_VERIFY_EXTERNAL = UInt8(42)
comptime _ID_OP_EXTERNAL_LOGIN = UInt8(43)
comptime _ID_OP_LINK_EXTERNAL = UInt8(44)
comptime _ID_OP_UNLINK_EXTERNAL = UInt8(45)
comptime _ID_OP_SET_EMAIL = UInt8(46)
comptime _ID_OP_EMAIL_CONFIRM_TOKEN = UInt8(47)
comptime _ID_OP_CONFIRM_EMAIL = UInt8(48)
comptime _ID_OP_SET_PHONE = UInt8(49)
comptime _ID_OP_UPDATE_PREFERENCES = UInt8(50)
comptime _ID_OP_PREFERENCES = UInt8(51)
comptime _ID_OP_ACCOUNT_SNAPSHOT = UInt8(52)
comptime _ID_OP_DELETE_ACCOUNT = UInt8(53)
comptime _ID_OP_DURABLE_REQUEST = UInt8(54)
comptime _ID_OP_PERSONAL_DATA_JOB = UInt8(55)
comptime _ID_OP_UPDATE_SECURITY_STAMP = UInt8(56)
comptime _ID_OP_ROTATE_KEYRING = UInt8(57)
comptime _ID_OP_RELOAD_KEYRING = UInt8(58)
comptime _ID_OP_AUTHORIZE_ONCE_RECENT = UInt8(59)
comptime _ID_OP_AUTHORIZE_POLICY = UInt8(60)
comptime _ID_OP_BOOTSTRAP_APPLY = UInt8(61)


struct _IdentityOwner(Movable, UnsafeAuditedCapture):
    var handle: c_size_t
    var tokio_keepalive: SharedTokioRuntime
    var control_memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        handle: c_size_t,
        var tokio_keepalive: SharedTokioRuntime,
        var control_memory: PreparedMemory,
    ):
        self.handle = handle
        self.tokio_keepalive = tokio_keepalive^
        self.control_memory = control_memory^

    def __deinit__(deinit self):
        if self.handle != c_size_t(0):
            ffi_identity_destroy(self.handle)


struct _IdentityOpCapture(Movable, UnsafeAuditedCapture):
    var kind: UInt8
    var bridge: c_size_t
    var owner_keepalive: Optional[SharedSlot[_IdentityOwner]]
    var grant_a: UInt64
    var grant_b: UInt64
    var uuid_a: Uuid16
    var uuid_b: Uuid16
    var flag_a: UInt8
    var flag_b: UInt8
    var flag_c: UInt8
    var count_u64: UInt64
    var str_a: String
    var str_b: String
    var str_c: String
    var sec_a: SecretBytes
    var sec_b: SecretBytes
    var bytes_a: List[UInt8]
    var headers: List[HttpHeader]
    var auth_reqs: List[AuthRequirement]
    var bootstrap_plan: Optional[BootstrapPlan]
    var init_error: Optional[IdentityError]
    var owns_grant_a: Bool
    var consumed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        kind: UInt8,
        bridge: c_size_t,
        var owner_keepalive: Optional[SharedSlot[_IdentityOwner]] = None,
        grant_a: UInt64 = UInt64(0),
        grant_b: UInt64 = UInt64(0),
        uuid_a: Uuid16 = Uuid16.nil(),
        uuid_b: Uuid16 = Uuid16.nil(),
        flag_a: UInt8 = UInt8(0),
        flag_b: UInt8 = UInt8(0),
        flag_c: UInt8 = UInt8(0),
        count_u64: UInt64 = UInt64(0),
        var str_a: String = String(""),
        var str_b: String = String(""),
        var str_c: String = String(""),
        var sec_a: SecretBytes = SecretBytes(),
        var sec_b: SecretBytes = SecretBytes(),
        var bytes_a: List[UInt8] = List[UInt8](),
        var headers: List[HttpHeader] = List[HttpHeader](),
        var auth_reqs: List[AuthRequirement] = List[AuthRequirement](),
        var bootstrap_plan: Optional[BootstrapPlan] = None,
        var init_error: Optional[IdentityError] = None,
        owns_grant_a: Bool = False,
    ):
        self.kind = kind
        self.bridge = bridge
        self.owner_keepalive = owner_keepalive^
        self.grant_a = grant_a
        self.grant_b = grant_b
        self.uuid_a = uuid_a.copy()
        self.uuid_b = uuid_b.copy()
        self.flag_a = flag_a
        self.flag_b = flag_b
        self.flag_c = flag_c
        self.count_u64 = count_u64
        self.str_a = str_a^
        self.str_b = str_b^
        self.str_c = str_c^
        self.sec_a = sec_a^
        self.sec_b = sec_b^
        self.bytes_a = bytes_a^
        self.headers = headers^
        self.auth_reqs = auth_reqs^
        self.bootstrap_plan = bootstrap_plan^
        self.init_error = init_error^
        self.owns_grant_a = owns_grant_a
        self.consumed = False

    def __deinit__(deinit self):
        if (
            self.owns_grant_a
            and not self.consumed
            and self.bridge != c_size_t(0)
            and self.grant_a != UInt64(0)
        ):
            ffi_identity_grant_release(self.bridge, self.grant_a)


def _build_c_admin_policies(
    control_mem: PreparedMemory,
    policies: AdminPolicyMap,
) raises MemoryError -> PreparedValues[CIdentityAdminPolicyRule]:
    var n = len(policies.rules)
    var out = PreparedValues[CIdentityAdminPolicyRule](control_mem, n)
    for i in range(n):
        ref r = policies.rules[i]
        out.append(
            CIdentityAdminPolicyRule(
                r.op_kind,
                r.req_kind,
                UInt8(1) if r.require_recent else UInt8(0),
                UInt8(0),
                UInt8(0),
                UInt8(0),
                UInt8(0),
                UInt8(0),
                CIdentitySlice.from_span(r.primary.as_bytes()),
                CIdentitySlice.from_span(r.secondary.as_bytes()),
            )
        )
    return out^


def _build_c_auth_requirements(
    control_mem: PreparedMemory,
    reqs: List[AuthRequirement],
) raises MemoryError -> PreparedValues[CIdentityAuthRequirement]:
    var n = len(reqs)
    var out = PreparedValues[CIdentityAuthRequirement](control_mem, n)
    for i in range(n):
        ref r = reqs[i]
        out.append(
            CIdentityAuthRequirement(
                r.kind,
                UInt8(0),
                UInt8(0),
                UInt8(0),
                UInt8(0),
                UInt8(0),
                UInt8(0),
                UInt8(0),
                CIdentitySlice.from_span(r.primary.as_bytes()),
                CIdentitySlice.from_span(r.secondary.as_bytes()),
            )
        )
    return out^


def _build_c_headers(
    control_mem: PreparedMemory,
    headers: List[HttpHeader],
) raises MemoryError -> PreparedValues[CIdentityHeaderPair]:
    var n = len(headers)
    var out = PreparedValues[CIdentityHeaderPair](control_mem, n)
    for i in range(n):
        out.append(
            CIdentityHeaderPair(
                CIdentitySlice.from_span(headers[i].name.as_bytes()),
                CIdentitySlice.from_span(headers[i].value.as_bytes()),
            )
        )
    return out^


struct _IdentityPendingOp[
    OutT: Movable & Deinitable,
    extract_fn: def(
        CIdentityOpOutcome, c_size_t, PreparedMemory
    ) thin -> Outcome[OutT, IdentityError],
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.OutT
    comptime E = FailureReason[IdentityError]

    var control_mem: PreparedMemory
    var cap: _IdentityOpCapture
    var op_handle: c_size_t
    var wake_ctx: c_size_t
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var control_mem: PreparedMemory,
        var cap: _IdentityOpCapture,
    ):
        self.control_mem = control_mem^
        self.cap = cap^
        self.op_handle = c_size_t(0)
        self.wake_ctx = c_size_t(0)
        self.done = False

    def _release_resources(mut self, cancel_op: Bool):
        if self.op_handle != c_size_t(0):
            if cancel_op:
                ffi_identity_op_cancel(self.op_handle)
            ffi_identity_op_destroy(self.op_handle)
            self.op_handle = c_size_t(0)
        if self.wake_ctx != c_size_t(0):
            unpin_and_drop[_IdentityWakeBox](self.wake_ctx)
            self.wake_ctx = c_size_t(0)
        if (
            self.cap.owns_grant_a
            and not self.cap.consumed
            and self.cap.bridge != c_size_t(0)
            and self.cap.grant_a != UInt64(0)
        ):
            ffi_identity_grant_release(self.cap.bridge, self.cap.grant_a)
            self.cap.consumed = True
        self.cap.sec_a.zeroize()
        self.cap.sec_b.zeroize()
        self.cap.owner_keepalive = None

    def __deinit__(deinit self):
        self._release_resources(cancel_op=True)

    def _start_native(mut self, mut out_status: Int32) -> c_size_t:
        var b = self.cap.bridge
        var w = self.wake_ctx
        var k = self.cap.kind
        if k == _ID_OP_REGISTER:
            var h = ffi_identity_register_start(
                b,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                self.cap.sec_a.as_c_slice(),
                w,
                _wake_identity_from_rust,
                out_status,
            )
            self.cap.sec_a.zeroize()
            return h
        if k == _ID_OP_LOGIN:
            var h = ffi_identity_login_start(
                b,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                self.cap.sec_a.as_c_slice(),
                self.cap.flag_a,
                self.cap.flag_b,
                w,
                _wake_identity_from_rust,
                out_status,
            )
            self.cap.sec_a.zeroize()
            return h
        if k == _ID_OP_ACCOUNT:
            return ffi_identity_account_start(
                b, self.cap.grant_a, w, _wake_identity_from_rust, out_status
            )
        if k == _ID_OP_CHANGE_PASSWORD:
            var h = ffi_identity_change_password_start(
                b,
                self.cap.grant_a,
                self.cap.sec_a.as_c_slice(),
                self.cap.sec_b.as_c_slice(),
                w,
                _wake_identity_from_rust,
                out_status,
            )
            self.cap.sec_a.zeroize()
            self.cap.sec_b.zeroize()
            return h
        if k == _ID_OP_REMOVE_PASSWORD:
            return ffi_identity_remove_password_start(
                b, self.cap.grant_a, w, _wake_identity_from_rust, out_status
            )
        if k == _ID_OP_PASSWORD_RECOVERY_TOKEN:
            return ffi_identity_password_recovery_token_start(
                b,
                self.cap.uuid_a.bytes,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_RECOVER_PASSWORD:
            var h = ffi_identity_recover_password_start(
                b,
                self.cap.uuid_a.bytes,
                self.cap.sec_a.as_c_slice(),
                self.cap.sec_b.as_c_slice(),
                w,
                _wake_identity_from_rust,
                out_status,
            )
            self.cap.sec_a.zeroize()
            self.cap.sec_b.zeroize()
            return h
        if k == _ID_OP_SIGN_IN_COOKIE:
            return ffi_identity_sign_in_cookie_start(
                b, self.cap.grant_a, w, _wake_identity_from_rust, out_status
            )
        if k == _ID_OP_AUTH_COOKIE:
            var ch: PreparedValues[CIdentityHeaderPair]
            try:
                ch = _build_c_headers(self.control_mem, self.cap.headers)
            except err:
                out_status = IdentityError.from_memory(err).code
                return c_size_t(0)
            var ptr = c_size_t(Int(ch.as_span().unsafe_ptr())) if len(
                ch
            ) > 0 else c_size_t(0)
            var h = ffi_identity_authenticate_cookie_start(
                b,
                ptr,
                c_size_t(len(ch)),
                w,
                _wake_identity_from_rust,
                out_status,
            )
            _ = ch^
            return h
        if k == _ID_OP_LOGOUT_COOKIE:
            var ch: PreparedValues[CIdentityHeaderPair]
            try:
                ch = _build_c_headers(self.control_mem, self.cap.headers)
            except err:
                out_status = IdentityError.from_memory(err).code
                return c_size_t(0)
            var ptr = c_size_t(Int(ch.as_span().unsafe_ptr())) if len(
                ch
            ) > 0 else c_size_t(0)
            var h = ffi_identity_logout_cookie_start(
                b,
                self.cap.grant_a,
                ptr,
                c_size_t(len(ch)),
                w,
                _wake_identity_from_rust,
                out_status,
            )
            _ = ch^
            return h
        if k == _ID_OP_SIGN_IN_BEARER:
            return ffi_identity_sign_in_bearer_start(
                b, self.cap.grant_a, w, _wake_identity_from_rust, out_status
            )
        if k == _ID_OP_REFRESH_BEARER:
            var h = ffi_identity_refresh_bearer_start(
                b,
                self.cap.sec_a.as_c_slice(),
                w,
                _wake_identity_from_rust,
                out_status,
            )
            self.cap.sec_a.zeroize()
            return h
        if k == _ID_OP_LOGOUT_BEARER:
            return ffi_identity_logout_bearer_start(
                b, self.cap.grant_a, w, _wake_identity_from_rust, out_status
            )
        if k == _ID_OP_AUTH_BEARER:
            var h = ffi_identity_authenticate_bearer_start(
                b,
                self.cap.sec_a.as_c_slice(),
                w,
                _wake_identity_from_rust,
                out_status,
            )
            self.cap.sec_a.zeroize()
            return h
        if k == _ID_OP_STORE_SESSION:
            return ffi_identity_store_session_start(
                b,
                self.cap.grant_a,
                self.cap.uuid_a.bytes,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_AUTH_STORED_SESSION:
            return ffi_identity_authenticate_stored_session_start(
                b,
                self.cap.uuid_a.bytes,
                self.cap.uuid_b.bytes,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_REVOKE_SESSION:
            return ffi_identity_revoke_session_start(
                b,
                self.cap.grant_a,
                self.cap.uuid_a.bytes,
                self.cap.uuid_b.bytes,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_ISSUE_ANTIFORGERY:
            var ch: PreparedValues[CIdentityHeaderPair]
            try:
                ch = _build_c_headers(self.control_mem, self.cap.headers)
            except err:
                out_status = IdentityError.from_memory(err).code
                return c_size_t(0)
            var ptr = c_size_t(Int(ch.as_span().unsafe_ptr())) if len(
                ch
            ) > 0 else c_size_t(0)
            var h = ffi_identity_issue_antiforgery_start(
                b,
                ptr,
                c_size_t(len(ch)),
                w,
                _wake_identity_from_rust,
                out_status,
            )
            _ = ch^
            return h
        if k == _ID_OP_VALIDATE_ANTIFORGERY:
            var ch: PreparedValues[CIdentityHeaderPair]
            try:
                ch = _build_c_headers(self.control_mem, self.cap.headers)
            except err:
                out_status = IdentityError.from_memory(err).code
                return c_size_t(0)
            var ptr = c_size_t(Int(ch.as_span().unsafe_ptr())) if len(
                ch
            ) > 0 else c_size_t(0)
            var h = ffi_identity_validate_antiforgery_start(
                b,
                ptr,
                c_size_t(len(ch)),
                w,
                _wake_identity_from_rust,
                out_status,
            )
            _ = ch^
            return h
        if k == _ID_OP_AUTHORIZE_ONCE:
            return ffi_identity_authorize_once_start(
                b,
                self.cap.grant_a,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                CIdentitySlice.from_span(self.cap.str_b.as_bytes()),
                self.cap.flag_a,
                self.cap.uuid_a.bytes,
                self.cap.flag_b,
                self.cap.flag_c,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_AUTHORIZE_ONCE_RECENT:
            return ffi_identity_authorize_once_recent_start(
                b,
                self.cap.grant_a,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                CIdentitySlice.from_span(self.cap.str_b.as_bytes()),
                self.cap.flag_a,
                self.cap.uuid_a.bytes,
                self.cap.flag_b,
                self.cap.flag_c,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_AUTHORIZE_POLICY:
            var creqs: PreparedValues[CIdentityAuthRequirement]
            try:
                creqs = _build_c_auth_requirements(
                    self.control_mem, self.cap.auth_reqs
                )
            except err:
                out_status = IdentityError.from_memory(err).code
                return c_size_t(0)
            var ptr = c_size_t(Int(creqs.as_span().unsafe_ptr())) if len(
                creqs
            ) > 0 else c_size_t(0)
            var h = ffi_identity_authorize_policy_start(
                b,
                self.cap.grant_a,
                ptr,
                c_size_t(len(creqs)),
                w,
                _wake_identity_from_rust,
                out_status,
            )
            _ = creqs^
            return h
        if k == _ID_OP_BOOTSTRAP_APPLY:
            if not self.cap.bootstrap_plan:
                out_status = IdentityError.Invalid
                return c_size_t(0)
            ref plan = self.cap.bootstrap_plan.value()
            var c_roles: PreparedValues[CIdentitySlice]
            var c_claims: PreparedValues[CIdentityBootstrapRoleClaim]
            var c_accts: PreparedValues[CIdentityBootstrapAccount]
            try:
                c_roles = PreparedValues[CIdentitySlice](
                    self.control_mem, len(plan.roles)
                )
                for i in range(len(plan.roles)):
                    c_roles.append(
                        CIdentitySlice.from_span(plan.roles[i].as_bytes())
                    )
                c_claims = PreparedValues[CIdentityBootstrapRoleClaim](
                    self.control_mem, len(plan.role_claims)
                )
                for i in range(len(plan.role_claims)):
                    ref rc = plan.role_claims[i]
                    c_claims.append(
                        CIdentityBootstrapRoleClaim(
                            CIdentitySlice.from_span(rc.role_name.as_bytes()),
                            CIdentitySlice.from_span(rc.claim_type.as_bytes()),
                            CIdentitySlice.from_span(rc.claim_value.as_bytes()),
                        )
                    )
                c_accts = PreparedValues[CIdentityBootstrapAccount](
                    self.control_mem, len(plan.accounts)
                )
                for i in range(len(plan.accounts)):
                    ref ac = plan.accounts[i]
                    c_accts.append(
                        CIdentityBootstrapAccount(
                            CIdentitySlice.from_span(ac.username.as_bytes()),
                            CIdentitySlice.from_span(ac.password.as_bytes()),
                            CIdentitySlice.from_span(ac.roles_csv.as_bytes()),
                        )
                    )
            except err:
                out_status = IdentityError.from_memory(err).code
                return c_size_t(0)
            var c_plan = CIdentityBootstrapPlan(
                c_size_t(Int(c_roles.as_span().unsafe_ptr())) if len(
                    c_roles
                ) > 0 else c_size_t(0),
                c_size_t(len(c_roles)),
                c_size_t(Int(c_claims.as_span().unsafe_ptr())) if len(
                    c_claims
                ) > 0 else c_size_t(0),
                c_size_t(len(c_claims)),
                c_size_t(Int(c_accts.as_span().unsafe_ptr())) if len(
                    c_accts
                ) > 0 else c_size_t(0),
                c_size_t(len(c_accts)),
            )
            var h = ffi_identity_bootstrap_apply_start(
                b,
                self.cap.grant_a,
                c_plan,
                w,
                _wake_identity_from_rust,
                out_status,
            )
            _ = c_accts^
            _ = c_claims^
            _ = c_roles^
            return h
        if k == _ID_OP_CREATE_ROLE:
            return ffi_identity_create_role_start(
                b,
                self.cap.grant_a,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_RENAME_ROLE:
            return ffi_identity_rename_role_start(
                b,
                self.cap.grant_a,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_DELETE_ROLE:
            return ffi_identity_delete_role_start(
                b, self.cap.grant_a, w, _wake_identity_from_rust, out_status
            )
        if k == _ID_OP_MUTATE_ROLE_CLAIM:
            return ffi_identity_mutate_role_claim_start(
                b,
                self.cap.grant_a,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                CIdentitySlice.from_span(self.cap.str_b.as_bytes()),
                self.cap.flag_a,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_MUTATE_ACCOUNT_ROLE:
            return ffi_identity_mutate_account_role_start(
                b,
                self.cap.grant_a,
                self.cap.uuid_a.bytes,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                self.cap.flag_a,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_MUTATE_USER_CLAIM:
            return ffi_identity_mutate_user_claim_start(
                b,
                self.cap.grant_a,
                self.cap.uuid_a.bytes,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                CIdentitySlice.from_span(self.cap.str_b.as_bytes()),
                self.cap.flag_a,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_ACCOUNTS_PAGE:
            return ffi_identity_accounts_page_start(
                b,
                self.cap.grant_a,
                UInt16(self.cap.count_u64),
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_ROLES_PAGE:
            return ffi_identity_roles_page_start(
                b,
                self.cap.grant_a,
                UInt16(self.cap.count_u64),
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_RESET_AUTHENTICATOR:
            return ffi_identity_reset_authenticator_start(
                b, self.cap.grant_a, w, _wake_identity_from_rust, out_status
            )
        if k == _ID_OP_ENABLE_AUTHENTICATOR:
            return ffi_identity_enable_authenticator_start(
                b,
                self.cap.grant_a,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_DISABLE_TWO_FACTOR:
            return ffi_identity_disable_two_factor_start(
                b, self.cap.grant_a, w, _wake_identity_from_rust, out_status
            )
        if k == _ID_OP_REGEN_RECOVERY_CODES:
            return ffi_identity_regenerate_recovery_codes_start(
                b,
                self.cap.grant_a,
                c_size_t(Int(self.cap.count_u64)),
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_COMPLETE_AUTHENTICATOR:
            return ffi_identity_complete_authenticator_start(
                b,
                self.cap.grant_a,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                self.cap.flag_a,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_COMPLETE_RECOVERY_CODE:
            var h = ffi_identity_complete_recovery_code_start(
                b,
                self.cap.grant_a,
                self.cap.sec_a.as_c_slice(),
                self.cap.flag_a,
                w,
                _wake_identity_from_rust,
                out_status,
            )
            self.cap.sec_a.zeroize()
            return h
        if k == _ID_OP_RETAIN_PENDING_BROWSER:
            var ch: PreparedValues[CIdentityHeaderPair]
            try:
                ch = _build_c_headers(self.control_mem, self.cap.headers)
            except err:
                out_status = IdentityError.from_memory(err).code
                return c_size_t(0)
            var ptr = c_size_t(Int(ch.as_span().unsafe_ptr())) if len(
                ch
            ) > 0 else c_size_t(0)
            var h = ffi_identity_retain_pending_browser_start(
                b,
                self.cap.grant_a,
                ptr,
                c_size_t(len(ch)),
                w,
                _wake_identity_from_rust,
                out_status,
            )
            _ = ch^
            return h
        if k == _ID_OP_RESUME_PENDING_BROWSER:
            var ch: PreparedValues[CIdentityHeaderPair]
            try:
                ch = _build_c_headers(self.control_mem, self.cap.headers)
            except err:
                out_status = IdentityError.from_memory(err).code
                return c_size_t(0)
            var ptr = c_size_t(Int(ch.as_span().unsafe_ptr())) if len(
                ch
            ) > 0 else c_size_t(0)
            var h = ffi_identity_resume_pending_browser_start(
                b,
                ptr,
                c_size_t(len(ch)),
                w,
                _wake_identity_from_rust,
                out_status,
            )
            _ = ch^
            return h
        if k == _ID_OP_BEGIN_PASSKEY_ENROLL:
            return ffi_identity_begin_passkey_enrollment_start(
                b,
                self.cap.grant_a,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_ENROLL_PASSKEY:
            return ffi_identity_enroll_passkey_start(
                b,
                self.cap.grant_a,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                CIdentitySlice.from_span(self.cap.str_b.as_bytes()),
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_PASSKEY_LOGIN_OPTS:
            return ffi_identity_passkey_login_options_start(
                b,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_PASSKEY_LOGIN:
            return ffi_identity_passkey_login_start(
                b,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_REMOVE_PASSKEY:
            var sl = CIdentitySlice.empty()
            if len(self.cap.bytes_a) > 0:
                sl = CIdentitySlice(
                    c_size_t(Int(self.cap.bytes_a.unsafe_ptr())),
                    c_size_t(len(self.cap.bytes_a)),
                )
            return ffi_identity_remove_passkey_start(
                b, self.cap.grant_a, sl, w, _wake_identity_from_rust, out_status
            )
        if k == _ID_OP_VERIFY_EXTERNAL:
            var h = ffi_identity_verify_external_start(
                b,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                CIdentitySlice.from_span(self.cap.str_b.as_bytes()),
                CIdentitySlice.from_span(self.cap.str_c.as_bytes()),
                self.cap.sec_a.as_c_slice(),
                w,
                _wake_identity_from_rust,
                out_status,
            )
            self.cap.sec_a.zeroize()
            return h
        if k == _ID_OP_EXTERNAL_LOGIN:
            return ffi_identity_external_login_start(
                b,
                self.cap.grant_a,
                self.cap.flag_a,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_LINK_EXTERNAL:
            return ffi_identity_link_external_start(
                b,
                self.cap.grant_a,
                self.cap.grant_b,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_UNLINK_EXTERNAL:
            return ffi_identity_unlink_external_start(
                b,
                self.cap.grant_a,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                CIdentitySlice.from_span(self.cap.str_b.as_bytes()),
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_SET_EMAIL:
            return ffi_identity_set_email_start(
                b,
                self.cap.grant_a,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_EMAIL_CONFIRM_TOKEN:
            return ffi_identity_email_confirmation_token_start(
                b, self.cap.grant_a, w, _wake_identity_from_rust, out_status
            )
        if k == _ID_OP_CONFIRM_EMAIL:
            var h = ffi_identity_confirm_email_start(
                b,
                self.cap.uuid_a.bytes,
                self.cap.sec_a.as_c_slice(),
                w,
                _wake_identity_from_rust,
                out_status,
            )
            self.cap.sec_a.zeroize()
            return h
        if k == _ID_OP_SET_PHONE:
            return ffi_identity_set_phone_number_start(
                b,
                self.cap.grant_a,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_UPDATE_PREFERENCES:
            var sl = CIdentitySlice.empty()
            if len(self.cap.bytes_a) > 0:
                sl = CIdentitySlice(
                    c_size_t(Int(self.cap.bytes_a.unsafe_ptr())),
                    c_size_t(len(self.cap.bytes_a)),
                )
            return ffi_identity_update_preferences_start(
                b,
                self.cap.grant_a,
                self.cap.uuid_a.bytes,
                self.cap.uuid_b.bytes,
                sl,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_PREFERENCES:
            return ffi_identity_preferences_start(
                b,
                self.cap.grant_a,
                self.cap.uuid_a.bytes,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_ACCOUNT_SNAPSHOT:
            return ffi_identity_account_snapshot_start(
                b, self.cap.grant_a, w, _wake_identity_from_rust, out_status
            )
        if k == _ID_OP_DELETE_ACCOUNT:
            return ffi_identity_delete_account_start(
                b, self.cap.grant_a, w, _wake_identity_from_rust, out_status
            )
        if k == _ID_OP_DURABLE_REQUEST:
            var sl = CIdentitySlice.empty()
            if len(self.cap.bytes_a) > 0:
                sl = CIdentitySlice(
                    c_size_t(Int(self.cap.bytes_a.unsafe_ptr())),
                    c_size_t(len(self.cap.bytes_a)),
                )
            return ffi_identity_durable_request_start(
                b,
                self.cap.grant_a,
                self.cap.flag_a,
                self.cap.uuid_a.bytes,
                sl,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_PERSONAL_DATA_JOB:
            return ffi_identity_personal_data_job_start(
                b,
                self.cap.grant_a,
                self.cap.uuid_a.bytes,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_UPDATE_SECURITY_STAMP:
            return ffi_identity_update_security_stamp_start(
                b, self.cap.grant_a, w, _wake_identity_from_rust, out_status
            )
        if k == _ID_OP_ROTATE_KEYRING:
            return ffi_identity_rotate_keyring_start(
                b,
                CIdentitySlice.from_span(self.cap.str_a.as_bytes()),
                self.cap.uuid_a.bytes,
                w,
                _wake_identity_from_rust,
                out_status,
            )
        if k == _ID_OP_RELOAD_KEYRING:
            return ffi_identity_reload_keyring_start(
                b, w, _wake_identity_from_rust, out_status
            )
        out_status = IdentityError.Invalid
        return c_size_t(0)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.cap.init_error:
            self.done = True
            var err = self.cap.init_error.take()
            self._release_resources(cancel_op=False)
            return Outcome[Self.A, Self.E].failure(Self.E.expected(err))
        if context.interrupted():
            self.done = True
            self._release_resources(cancel_op=True)
            return Outcome[Self.A, Self.E].failure(Self.E.interrupted())
        if self.op_handle == c_size_t(0):
            try:
                var maybe_waker = context.arm_return_waker()
                self.wake_ctx = pin_in_memory[_IdentityWakeBox](
                    self.control_mem, _IdentityWakeBox(maybe_waker^)
                )
            except err:
                self.done = True
                self._release_resources(cancel_op=False)
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(err))
                )
            var start_st = IDENTITY_ERR_DEFECT
            self.op_handle = self._start_native(start_st)
            if self.op_handle == c_size_t(0) or start_st != IDENTITY_OK:
                self.done = True
                self._release_resources(cancel_op=False)
                return Outcome[Self.A, Self.E].failure(
                    Self.E.expected(IdentityError.from_status(start_st))
                )
            self.cap.consumed = True
        var outcome = CIdentityOpOutcome.zeroed()
        var poll_res = ffi_identity_op_poll(self.op_handle, outcome)
        if poll_res == IDENTITY_PENDING:
            try:
                var maybe_waker = context.arm_return_waker()
                if case .some(var w) = maybe_waker^:
                    pinned_ptr[_IdentityWakeBox](self.wake_ctx)[].install(w^)
            except mem_err:
                self.done = True
                self._release_resources(cancel_op=True)
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(mem_err))
                )
            return None
        self.done = True
        var br = self.cap.bridge
        self._release_resources(cancel_op=False)
        if outcome.status != IDENTITY_OK:
            _destroy_result(outcome.result_handle)
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(
                    IdentityError.from_status(
                        outcome.status, outcome.http_status
                    )
                )
            )
        var extracted = Self.extract_fn(outcome, br, self.control_mem)
        try:
            return Outcome[Self.A, Self.E].success(extracted^.take())
        except err:
            return Outcome[Self.A, Self.E].failure(Self.E.expected(err))

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect(500, "effect_server_identity async op lost")
        )


def _make_identity_pending_op[
    OutT: Movable & Deinitable,
    extract_fn: def(
        CIdentityOpOutcome, c_size_t, PreparedMemory
    ) thin -> Outcome[OutT, IdentityError],
    R: HasMemory & Deinitable,
](
    var cap: _IdentityOpCapture, mut env: R, ctx: RunContext
) raises MemoryError -> _IdentityPendingOp[OutT, extract_fn]:
    return _IdentityPendingOp[OutT, extract_fn](env.memory().try_clone(), cap^)


def _make_identity_effect[
    OutT: Movable & Deinitable,
    extract_fn: def(
        CIdentityOpOutcome, c_size_t, PreparedMemory
    ) thin -> Outcome[OutT, IdentityError],
    R: HasMemory & Deinitable,
](
    construction: EffectConstruction[IdentityError, R],
    var cap: _IdentityOpCapture,
) -> Effect[OutT, IdentityError, R]:
    return Effect[OutT, IdentityError, R].pending_once_reason_with_storage[
        _IdentityOpCapture,
        _IdentityPendingOp[OutT, extract_fn],
        _make_identity_pending_op[OutT, extract_fn, R],
    ](construction, cap^)


# ---------------------------------------------------------------------------
# Extractors (thin C-ABI -> typed Mojo outcomes + automatic result buffer drop)
# ---------------------------------------------------------------------------


def _extract_unit(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[NoneType, IdentityError]:
    _destroy_result(outcome.result_handle)
    return Outcome[NoneType, IdentityError].success(None)


def _extract_bool(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[Bool, IdentityError]:
    _destroy_result(outcome.result_handle)
    return Outcome[Bool, IdentityError].success(outcome.bool_val != UInt8(0))


def _extract_uuid(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[Uuid16, IdentityError]:
    _destroy_result(outcome.result_handle)
    var id = Uuid16(outcome.record_id.copy())
    if id.is_nil():
        id = Uuid16(outcome.user_id.copy())
    return Outcome[Uuid16, IdentityError].success(id^)


def _extract_string(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[String, IdentityError]:
    var s = _read_result_field_string(outcome.result_handle, 0)
    _destroy_result(outcome.result_handle)
    return Outcome[String, IdentityError].success(s^)


def _extract_secret(
    outcome: CIdentityOpOutcome, bridge: c_size_t, control_mem: PreparedMemory
) -> Outcome[SecretBytes, IdentityError]:
    try:
        var sec = _read_result_field_secret(
            outcome.result_handle, 0, control_mem
        )
        _destroy_result(outcome.result_handle)
        return Outcome[SecretBytes, IdentityError].success(sec^)
    except err:
        _destroy_result(outcome.result_handle)
        return Outcome[SecretBytes, IdentityError].failure(err)


def _extract_registered(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[RegisteredAccount, IdentityError]:
    var uname = _read_result_field_string(outcome.result_handle, 0)
    _destroy_result(outcome.result_handle)
    return Outcome[RegisteredAccount, IdentityError].success(
        RegisteredAccount(Uuid16(outcome.user_id.copy()), uname^)
    )


def _extract_login(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[LoginResult, IdentityError]:
    _destroy_result(outcome.result_handle)
    var uid = Uuid16(outcome.user_id.copy())
    if outcome.outcome_kind == LOGIN_OUTCOME_COMPLETED:
        return Outcome[LoginResult, IdentityError].success(
            LoginResult(
                outcome.outcome_kind,
                bridge,
                outcome.primary_grant_id,
                None,
                uid,
            )
        )
    if outcome.outcome_kind == LOGIN_OUTCOME_PENDING:
        return Outcome[LoginResult, IdentityError].success(
            LoginResult(
                outcome.outcome_kind,
                c_size_t(0),
                UInt64(0),
                PendingLoginGrant(bridge, outcome.primary_grant_id),
                uid,
            )
        )
    return Outcome[LoginResult, IdentityError].success(
        LoginResult(outcome.outcome_kind, c_size_t(0), UInt64(0), None, uid)
    )


def _extract_account_summary(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[AccountSummary, IdentityError]:
    var u = _read_result_field_string(outcome.result_handle, 0)
    var e = _read_result_field_string(outcome.result_handle, 1)
    var p = _read_result_field_string(outcome.result_handle, 2)
    var m = _read_result_field_string(outcome.result_handle, 3)
    _destroy_result(outcome.result_handle)
    return Outcome[AccountSummary, IdentityError].success(
        AccountSummary(
            Uuid16(outcome.user_id.copy()),
            u^,
            e^,
            p^,
            m^,
            outcome.bool_val != UInt8(0),
        )
    )


def _extract_cookie_sign_in(
    outcome: CIdentityOpOutcome, bridge: c_size_t, control_mem: PreparedMemory
) -> Outcome[CookieSignInResult, IdentityError]:
    var actor = SelfGrant(
        bridge, outcome.primary_grant_id, Uuid16(outcome.user_id.copy())
    )
    try:
        var hdr = _read_result_field_secret(
            outcome.result_handle, 0, control_mem
        )
        _destroy_result(outcome.result_handle)
        return Outcome[CookieSignInResult, IdentityError].success(
            CookieSignInResult(actor^, hdr^)
        )
    except err:
        _destroy_result(outcome.result_handle)
        _ = actor^
        return Outcome[CookieSignInResult, IdentityError].failure(err)


def _extract_cookie_auth(
    outcome: CIdentityOpOutcome, bridge: c_size_t, control_mem: PreparedMemory
) -> Outcome[CookieAuthResult, IdentityError]:
    var actor_opt: Optional[SelfGrant] = None
    if (
        outcome.outcome_kind == COOKIE_AUTH_AUTHENTICATED
        and outcome.primary_grant_id != UInt64(0)
    ):
        actor_opt = SelfGrant(
            bridge, outcome.primary_grant_id, Uuid16(outcome.user_id.copy())
        )
    try:
        var cookie_opt: Optional[SecretBytes] = None
        if outcome.result_handle != c_size_t(0):
            cookie_opt = _read_result_field_secret(
                outcome.result_handle, 0, control_mem
            )
        _destroy_result(outcome.result_handle)
        return Outcome[CookieAuthResult, IdentityError].success(
            CookieAuthResult(outcome.outcome_kind, actor_opt^, cookie_opt^)
        )
    except err:
        _destroy_result(outcome.result_handle)
        _ = actor_opt^
        return Outcome[CookieAuthResult, IdentityError].failure(err)


def _extract_bearer(
    outcome: CIdentityOpOutcome, bridge: c_size_t, control_mem: PreparedMemory
) -> Outcome[BearerTokens, IdentityError]:
    var actor = SelfGrant(
        bridge, outcome.primary_grant_id, Uuid16(outcome.user_id.copy())
    )
    try:
        var access = _read_result_field_secret(
            outcome.result_handle, 0, control_mem
        )
        var refresh = _read_result_field_secret(
            outcome.result_handle, 1, control_mem
        )
        _destroy_result(outcome.result_handle)
        return Outcome[BearerTokens, IdentityError].success(
            BearerTokens(actor^, access^, refresh^, outcome.aux_u64)
        )
    except err:
        _destroy_result(outcome.result_handle)
        _ = actor^
        return Outcome[BearerTokens, IdentityError].failure(err)


def _extract_opt_self_grant(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[Optional[SelfGrant], IdentityError]:
    _destroy_result(outcome.result_handle)
    if outcome.bool_val == UInt8(0) or outcome.primary_grant_id == UInt64(0):
        return Outcome[Optional[SelfGrant], IdentityError].success(None)
    return Outcome[Optional[SelfGrant], IdentityError].success(
        SelfGrant(
            bridge, outcome.primary_grant_id, Uuid16(outcome.user_id.copy())
        )
    )


def _extract_stored_session(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[StoredSessionResult, IdentityError]:
    _destroy_result(outcome.result_handle)
    var actor = SelfGrant(
        bridge, outcome.primary_grant_id, Uuid16(outcome.user_id.copy())
    )
    return Outcome[StoredSessionResult, IdentityError].success(
        StoredSessionResult(actor^, Uuid16(outcome.record_id.copy()))
    )


def _extract_antiforgery(
    outcome: CIdentityOpOutcome, bridge: c_size_t, control_mem: PreparedMemory
) -> Outcome[AntiforgeryBundle, IdentityError]:
    try:
        var tok = _read_result_field_secret(
            outcome.result_handle, 0, control_mem
        )
        var sc = _read_result_field_secret(
            outcome.result_handle, 1, control_mem
        )
        var body = _read_result_field_string(outcome.result_handle, 2)
        _destroy_result(outcome.result_handle)
        return Outcome[AntiforgeryBundle, IdentityError].success(
            AntiforgeryBundle(tok^, sc^, body^)
        )
    except err:
        _destroy_result(outcome.result_handle)
        return Outcome[AntiforgeryBundle, IdentityError].failure(err)


def _extract_permission_grant(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[PermissionGrant, IdentityError]:
    _destroy_result(outcome.result_handle)
    return Outcome[PermissionGrant, IdentityError].success(
        PermissionGrant(
            bridge, outcome.primary_grant_id, Uuid16(outcome.record_id.copy())
        )
    )


def _extract_scope_grant(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[ScopeGrant, IdentityError]:
    _destroy_result(outcome.result_handle)
    return Outcome[ScopeGrant, IdentityError].success(
        ScopeGrant(
            bridge, outcome.primary_grant_id, Uuid16(outcome.record_id.copy())
        )
    )


def _extract_role_grant(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[RoleGrant, IdentityError]:
    _destroy_result(outcome.result_handle)
    return Outcome[RoleGrant, IdentityError].success(
        RoleGrant(
            bridge, outcome.primary_grant_id, Uuid16(outcome.record_id.copy())
        )
    )


def _extract_role_view(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[RoleView, IdentityError]:
    var nm = _read_result_field_string(outcome.result_handle, 0)
    _destroy_result(outcome.result_handle)
    return Outcome[RoleView, IdentityError].success(
        RoleView(Uuid16(outcome.record_id.copy()), nm^)
    )


def _extract_page_listing(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[PageListing, IdentityError]:
    var csv = _read_result_field_string(outcome.result_handle, 0)
    _destroy_result(outcome.result_handle)
    return Outcome[PageListing, IdentityError].success(
        PageListing(outcome.aux_u64, csv^)
    )


def _extract_enrollment_grant(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[EnrollmentGrant, IdentityError]:
    var json = _read_result_field_string(outcome.result_handle, 0)
    _destroy_result(outcome.result_handle)
    return Outcome[EnrollmentGrant, IdentityError].success(
        EnrollmentGrant(bridge, outcome.primary_grant_id, json^)
    )


def _extract_opt_pending(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[Optional[PendingLoginGrant], IdentityError]:
    _destroy_result(outcome.result_handle)
    if outcome.bool_val == UInt8(0) or outcome.primary_grant_id == UInt64(0):
        return Outcome[Optional[PendingLoginGrant], IdentityError].success(None)
    return Outcome[Optional[PendingLoginGrant], IdentityError].success(
        PendingLoginGrant(bridge, outcome.primary_grant_id)
    )


def _extract_opt_external(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[Optional[VerifiedExternalGrant], IdentityError]:
    _destroy_result(outcome.result_handle)
    if outcome.bool_val == UInt8(0) or outcome.primary_grant_id == UInt64(0):
        return Outcome[Optional[VerifiedExternalGrant], IdentityError].success(
            None
        )
    return Outcome[Optional[VerifiedExternalGrant], IdentityError].success(
        VerifiedExternalGrant(bridge, outcome.primary_grant_id)
    )


def _extract_preference(
    outcome: CIdentityOpOutcome, bridge: c_size_t, _control_mem: PreparedMemory
) -> Outcome[PreferenceDocument, IdentityError]:
    var bytes = _read_result_field_bytes(outcome.result_handle, 0)
    _destroy_result(outcome.result_handle)
    return Outcome[PreferenceDocument, IdentityError].success(
        PreferenceDocument(
            outcome.bool_val != UInt8(0),
            Uuid16(outcome.record_id.copy()),
            bytes^,
        )
    )


def _build_c_config[
    Caps: UInt32, Policies: UInt32
](
    config: IdentityServiceConfig,
    admin_policies_ptr: c_size_t,
    admin_policies_len: c_size_t,
) raises IdentityError -> CIdentityConfig:
    if (
        config.cookie_policy.cookie_header_limit_bytes <= 0
        or config.bearer_header_limit_bytes <= 0
    ):
        raise IdentityError.configuration()
    return CIdentityConfig(
        config.grant_policy.self_lifetime_secs,
        config.grant_policy.recent_lifetime_secs,
        config.cookie_policy.session_lifetime_secs,
        config.bearer_lifetime_secs,
        c_size_t(config.cookie_policy.cookie_header_limit_bytes),
        c_size_t(config.bearer_header_limit_bytes),
        config.password_crypto.iterations,
        Policies,
        Caps,
        config.cookie_policy.same_site,
        UInt8(1) if config.cookie_policy.secure else UInt8(0),
        UInt8(1) if config.cookie_policy.http_only else UInt8(0),
        UInt8(1) if config.cookie_policy.allow_refresh else UInt8(0),
        CIdentitySlice.from_span(config.auth_scheme.as_bytes()),
        CIdentitySlice.from_span(config.cookie_policy.cookie_name.as_bytes()),
        CIdentitySlice.from_span(config.cookie_policy.cookie_path.as_bytes()),
        CIdentitySlice.from_span(config.trusted_origin.as_bytes()),
        CIdentitySlice.from_span(config.initial_keyring_xml.as_bytes()),
        CIdentitySlice.from_span(config.passkey_rp_id.as_bytes()),
        CIdentitySlice.from_span(config.passkey_rp_name.as_bytes()),
        CIdentitySlice.from_span(config.passkey_origin.as_bytes()),
        CIdentitySlice.from_span(config.external_shared_secret.as_bytes()),
        CIdentitySlice.from_span(config.key_repo_owner.as_bytes()),
        CIdentitySlice.from_span(config.default_registration_roles.as_bytes()),
        admin_policies_ptr,
        admin_policies_len,
    )


# ---------------------------------------------------------------------------
# IdentityHandle[Caps, Policies]
# ---------------------------------------------------------------------------


struct IdentityHandle[Caps: UInt32, Policies: UInt32](
    Movable, UnsafeAuditedCapture
):
    """Compile-time policy- and capability-gated handle over untouched `crates/effect_server_identity`.
    """

    var _owner: SharedSlot[_IdentityOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def __init__(out self, var owner: SharedSlot[_IdentityOwner]):
        self._owner = owner^

    @staticmethod
    def open_memory(
        identity_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        tokio_runtime: SharedTokioRuntime,
        capacities: IdentityCapacity,
        budget: IdentitySegmentBudget,
        config: IdentityServiceConfig,
    ) raises IdentityError -> Self:
        """Create a store-agnostic in-memory `IdentityHandle` inside `Region[IdentitySegment]`.
        """
        if not validate_identity_capacities(capacities):
            raise IdentityError.invalid()
        var c_admin_rules: PreparedValues[CIdentityAdminPolicyRule]
        var tokio_clone: SharedTokioRuntime
        var vtable: CIdentityAllocatorVTable
        try:
            c_admin_rules = _build_c_admin_policies(
                control_memory, config.admin_policies
            )
            tokio_clone = tokio_runtime.try_clone()
            vtable = export_identity_region_allocator(
                identity_segment_allocator, control_memory
            )
        except err:
            raise IdentityError.from_memory(err)
        var ap_ptr = c_size_t(
            Int(c_admin_rules.as_span().unsafe_ptr())
        ) if len(c_admin_rules) > 0 else c_size_t(0)
        var c_cfg = _build_c_config[Self.Caps, Self.Policies](
            config, ap_ptr, c_size_t(len(c_admin_rules))
        )

        var status = IDENTITY_ERR_DEFECT
        var raw = ffi_identity_create_memory(
            vtable,
            tokio_clone.raw_handle(),
            CIdentityCapacities.from_config(capacities),
            CIdentitySegmentBudget.from_config(budget),
            c_cfg,
            status,
        )
        _ = c_admin_rules^
        if raw == c_size_t(0) or status != IDENTITY_OK:
            raise IdentityError.from_status(status)

        try:
            var ctrl_clone = control_memory.try_clone()
            var slot = (
                control_memory.reserve[_IdentityOwner]()
                .initialize(_IdentityOwner(raw, tokio_clone^, ctrl_clone^))
                .share()
            )
            return Self(slot^)
        except err:
            ffi_identity_destroy(raw)
            raise IdentityError.from_memory(err)

    @staticmethod
    def open_from_sql_kernel_ptr(
        identity_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        tokio_runtime: SharedTokioRuntime,
        sql_kernel_ptr: c_size_t,
        capacities: IdentityCapacity,
        budget: IdentitySegmentBudget,
        config: IdentityServiceConfig,
    ) raises IdentityError -> Self:
        """Create a `SqlxIdentityStore::from_kernel`-backed handle sharing `effect_sql`'s `SqlKernel`.
        """
        if sql_kernel_ptr == c_size_t(0) or not validate_identity_capacities(
            capacities
        ):
            raise IdentityError.invalid()
        var c_admin_rules: PreparedValues[CIdentityAdminPolicyRule]
        var tokio_clone: SharedTokioRuntime
        var vtable: CIdentityAllocatorVTable
        try:
            c_admin_rules = _build_c_admin_policies(
                control_memory, config.admin_policies
            )
            tokio_clone = tokio_runtime.try_clone()
            vtable = export_identity_region_allocator(
                identity_segment_allocator, control_memory
            )
        except err:
            raise IdentityError.from_memory(err)
        var ap_ptr = c_size_t(
            Int(c_admin_rules.as_span().unsafe_ptr())
        ) if len(c_admin_rules) > 0 else c_size_t(0)
        var c_cfg = _build_c_config[Self.Caps, Self.Policies](
            config, ap_ptr, c_size_t(len(c_admin_rules))
        )

        var status = IDENTITY_ERR_DEFECT
        var raw = ffi_identity_create_from_sql_kernel(
            vtable,
            tokio_clone.raw_handle(),
            sql_kernel_ptr,
            CIdentityCapacities.from_config(capacities),
            CIdentitySegmentBudget.from_config(budget),
            c_cfg,
            status,
        )
        _ = c_admin_rules^
        if raw == c_size_t(0) or status != IDENTITY_OK:
            raise IdentityError.from_status(status)

        try:
            var ctrl_clone = control_memory.try_clone()
            var slot = (
                control_memory.reserve[_IdentityOwner]()
                .initialize(_IdentityOwner(raw, tokio_clone^, ctrl_clone^))
                .share()
            )
            return Self(slot^)
        except err:
            ffi_identity_destroy(raw)
            raise IdentityError.from_memory(err)

    @inline(.always)
    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    @inline(.always)
    def raw_handle(self) -> c_size_t:
        return self._owner.value().handle

    def _control_memory(self) -> ref[self] PreparedMemory:
        return self._owner.value().control_memory

    def active_grant_count(self) -> Int:
        return Int(ffi_identity_grant_active_count(self.raw_handle()))

    def memory_report(self) raises IdentityError -> IdentityMemorySnapshot:
        var raw = CIdentityMemoryReport.zeroed()
        var st = ffi_identity_memory_report(self.raw_handle(), raw)
        if st != IDENTITY_OK:
            raise IdentityError.from_status(st)
        return IdentityMemorySnapshot.from_c(raw)

    def keyring_revision(self) raises IdentityError -> Uuid16:
        var rev = Uuid16.nil()
        var st = ffi_identity_keyring_revision(self.raw_handle(), rev.bytes)
        if st != IDENTITY_OK:
            raise IdentityError.from_status(st)
        return rev^

    def take_bootstrap_handle(
        self,
    ) raises IdentityError -> IdentityBootstrapHandle:
        """Acquire the single-use linear startup `IdentityBootstrapHandle`.

        Succeeds at most once before `seal_bootstrap()` is called; all subsequent
        calls fail with `IdentityError.unauthorized()`.
        """
        var gid = UInt64(0)
        var st = ffi_identity_bootstrap_acquire(self.raw_handle(), gid)
        if st != IDENTITY_OK or gid == UInt64(0):
            raise IdentityError.from_status(st)
        return IdentityBootstrapHandle(self.raw_handle(), gid)

    def seal_bootstrap(self):
        """Permanently seal startup bootstrap so no future `IdentityBootstrapHandle` can be acquired.
        """
        ffi_identity_bootstrap_seal(self.raw_handle())

    def apply_bootstrap[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var bootstrap: IdentityBootstrapHandle,
        plan: BootstrapPlan,
    ) -> Effect[NoneType, IdentityError, R]:
        """Execute an idempotent startup RBAC seed plan consuming linear `IdentityBootstrapHandle`.
        """
        var gid = bootstrap^._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_BOOTSTRAP_APPLY,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                bootstrap_plan=plan.copy(),
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def split_completed_login(
        self, var completed: CompletedLogin
    ) raises IdentityError -> SplitGrants:
        """Consume a linear `CompletedLogin` into ordinary `SelfGrant` + affine single-use `RecentSelfGrant`.
        """
        var gid = completed^._consume_id()
        var out = CIdentityOpOutcome.zeroed()
        var st = ffi_identity_split_completed_login(self.raw_handle(), gid, out)
        if st != IDENTITY_OK:
            raise IdentityError.from_status(st, out.http_status)
        var uid = Uuid16(out.user_id.copy())
        var br = self.raw_handle()
        return SplitGrants(
            SelfGrant(br, out.primary_grant_id, uid),
            RecentSelfGrant(br, out.secondary_grant_id, uid),
        )

    def _clone_owner(
        self, mut out_err: Optional[IdentityError]
    ) -> Optional[SharedSlot[_IdentityOwner]]:
        try:
            return self._owner.try_clone()
        except err:
            out_err = IdentityError.from_memory(err)
            return None

    # ---- Accounts & Passwords (CAP_PASSWORD) ----

    def register[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        username: String,
        var password: SecretBytes,
    ) -> Effect[RegisteredAccount, IdentityError, R] where (
        Self.Caps & CAP_PASSWORD
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_PASSWORD) != UInt32(
            0
        ), "register requires CAP_PASSWORD"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[RegisteredAccount, _extract_registered, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_REGISTER,
                self.raw_handle(),
                owner_keepalive=ka^,
                str_a=username.copy(),
                sec_a=password^,
                init_error=err^,
            ),
        )

    def login[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        username: String,
        var password: SecretBytes,
        persistent: Bool = False,
        lockout_on_failure: Bool = True,
    ) -> Effect[LoginResult, IdentityError, R] where (
        Self.Caps & CAP_PASSWORD
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_PASSWORD) != UInt32(
            0
        ), "login requires CAP_PASSWORD"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[LoginResult, _extract_login, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_LOGIN,
                self.raw_handle(),
                owner_keepalive=ka^,
                flag_a=UInt8(1) if persistent else UInt8(0),
                flag_b=UInt8(1) if lockout_on_failure else UInt8(0),
                str_a=username.copy(),
                sec_a=password^,
                init_error=err^,
            ),
        )

    def account[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
    ) -> Effect[AccountSummary, IdentityError, R]:
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[
            AccountSummary, _extract_account_summary, R
        ](
            construction,
            _IdentityOpCapture(
                _ID_OP_ACCOUNT,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                init_error=err^,
            ),
        )

    def change_password[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RecentSelfGrant,
        var current_password: SecretBytes,
        var new_password: SecretBytes,
    ) -> Effect[Uuid16, IdentityError, R] where (
        Self.Caps & CAP_PASSWORD
    ) != UInt32(
        0
    ):
        """Change password using an affine single-use `RecentSelfGrant` (refuses `SelfGrant`).
        """
        comptime assert (Self.Caps & CAP_PASSWORD) != UInt32(
            0
        ), "change_password requires CAP_PASSWORD"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[Uuid16, _extract_uuid, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_CHANGE_PASSWORD,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                sec_a=current_password^,
                sec_b=new_password^,
                init_error=err^,
            ),
        )

    def remove_password[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RecentSelfGrant,
    ) -> Effect[Uuid16, IdentityError, R] where (
        Self.Caps & CAP_PASSWORD
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_PASSWORD) != UInt32(
            0
        ), "remove_password requires CAP_PASSWORD"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[Uuid16, _extract_uuid, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_REMOVE_PASSWORD,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                init_error=err^,
            ),
        )

    def password_recovery_token[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        user_id: Uuid16,
    ) -> Effect[SecretBytes, IdentityError, R] where (
        Self.Caps & CAP_PASSWORD
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_PASSWORD) != UInt32(
            0
        ), "password_recovery_token requires CAP_PASSWORD"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[SecretBytes, _extract_secret, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_PASSWORD_RECOVERY_TOKEN,
                self.raw_handle(),
                owner_keepalive=ka^,
                uuid_a=user_id,
                init_error=err^,
            ),
        )

    def recover_password[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        user_id: Uuid16,
        var token: SecretBytes,
        var new_password: SecretBytes,
    ) -> Effect[Uuid16, IdentityError, R] where (
        Self.Caps & CAP_PASSWORD
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_PASSWORD) != UInt32(
            0
        ), "recover_password requires CAP_PASSWORD"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[Uuid16, _extract_uuid, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_RECOVER_PASSWORD,
                self.raw_handle(),
                owner_keepalive=ka^,
                uuid_a=user_id,
                sec_a=token^,
                sec_b=new_password^,
                init_error=err^,
            ),
        )

    # ---- Cookies (POL_COOKIES) ----

    def sign_in_cookie[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var completed: CompletedLogin,
    ) -> Effect[CookieSignInResult, IdentityError, R] where (
        Self.Policies & POL_COOKIES
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_COOKIES) != UInt32(
            0
        ), "sign_in_cookie requires POL_COOKIES"
        var gid = completed^._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[
            CookieSignInResult, _extract_cookie_sign_in, R
        ](
            construction,
            _IdentityOpCapture(
                _ID_OP_SIGN_IN_COOKIE,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def authenticate_cookie[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var headers: List[HttpHeader],
    ) -> Effect[CookieAuthResult, IdentityError, R] where (
        Self.Policies & POL_COOKIES
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_COOKIES) != UInt32(
            0
        ), "authenticate_cookie requires POL_COOKIES"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[CookieAuthResult, _extract_cookie_auth, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_AUTH_COOKIE,
                self.raw_handle(),
                owner_keepalive=ka^,
                headers=headers^,
                init_error=err^,
            ),
        )

    def logout_cookie[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
        var headers: List[HttpHeader],
    ) -> Effect[String, IdentityError, R] where (
        Self.Policies & POL_COOKIES
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_COOKIES) != UInt32(
            0
        ), "logout_cookie requires POL_COOKIES"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[String, _extract_string, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_LOGOUT_COOKIE,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                headers=headers^,
                init_error=err^,
            ),
        )

    # ---- Bearer Tokens (POL_BEARER) ----

    def issue_bearer[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var completed: CompletedLogin,
    ) -> Effect[BearerTokens, IdentityError, R] where (
        Self.Policies & POL_BEARER
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_BEARER) != UInt32(
            0
        ), "issue_bearer requires POL_BEARER"
        var gid = completed^._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[BearerTokens, _extract_bearer, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_SIGN_IN_BEARER,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def refresh_bearer[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var refresh_token: SecretBytes,
    ) -> Effect[BearerTokens, IdentityError, R] where (
        Self.Policies & POL_BEARER
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_BEARER) != UInt32(
            0
        ), "refresh_bearer requires POL_BEARER"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[BearerTokens, _extract_bearer, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_REFRESH_BEARER,
                self.raw_handle(),
                owner_keepalive=ka^,
                sec_a=refresh_token^,
                init_error=err^,
            ),
        )

    def logout_bearer[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Policies & POL_BEARER
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_BEARER) != UInt32(
            0
        ), "logout_bearer requires POL_BEARER"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_LOGOUT_BEARER,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                init_error=err^,
            ),
        )

    def authenticate_bearer[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var access_token: SecretBytes,
    ) -> Effect[Optional[SelfGrant], IdentityError, R] where (
        Self.Policies & POL_BEARER
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_BEARER) != UInt32(
            0
        ), "authenticate_bearer requires POL_BEARER"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[
            Optional[SelfGrant], _extract_opt_self_grant, R
        ](
            construction,
            _IdentityOpCapture(
                _ID_OP_AUTH_BEARER,
                self.raw_handle(),
                owner_keepalive=ka^,
                sec_a=access_token^,
                init_error=err^,
            ),
        )

    # ---- Stored Sessions (CAP_SESSIONS) ----

    def store_session[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var completed: CompletedLogin,
        session_id: Uuid16,
    ) -> Effect[StoredSessionResult, IdentityError, R] where (
        Self.Caps & CAP_SESSIONS
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_SESSIONS) != UInt32(
            0
        ), "store_session requires CAP_SESSIONS"
        var gid = completed^._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[
            StoredSessionResult, _extract_stored_session, R
        ](
            construction,
            _IdentityOpCapture(
                _ID_OP_STORE_SESSION,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                uuid_a=session_id,
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def authenticate_stored_session[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        owner_id: Uuid16,
        session_id: Uuid16,
    ) -> Effect[Optional[SelfGrant], IdentityError, R] where (
        Self.Caps & CAP_SESSIONS
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_SESSIONS) != UInt32(
            0
        ), "authenticate_stored_session requires CAP_SESSIONS"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[
            Optional[SelfGrant], _extract_opt_self_grant, R
        ](
            construction,
            _IdentityOpCapture(
                _ID_OP_AUTH_STORED_SESSION,
                self.raw_handle(),
                owner_keepalive=ka^,
                uuid_a=owner_id,
                uuid_b=session_id,
                init_error=err^,
            ),
        )

    def revoke_session[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
        session_id: Uuid16,
        expected_revision: Uuid16,
    ) -> Effect[Bool, IdentityError, R] where (
        Self.Caps & CAP_SESSIONS
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_SESSIONS) != UInt32(
            0
        ), "revoke_session requires CAP_SESSIONS"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[Bool, _extract_bool, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_REVOKE_SESSION,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                uuid_a=session_id,
                uuid_b=expected_revision,
                init_error=err^,
            ),
        )

    # ---- Browser Antiforgery / CSRF (POL_BROWSER_CSRF) ----

    def issue_antiforgery[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var headers: List[HttpHeader],
    ) -> Effect[AntiforgeryBundle, IdentityError, R] where (
        Self.Policies & POL_BROWSER_CSRF
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_BROWSER_CSRF) != UInt32(
            0
        ), "issue_antiforgery requires POL_BROWSER_CSRF"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[
            AntiforgeryBundle, _extract_antiforgery, R
        ](
            construction,
            _IdentityOpCapture(
                _ID_OP_ISSUE_ANTIFORGERY,
                self.raw_handle(),
                owner_keepalive=ka^,
                headers=headers^,
                init_error=err^,
            ),
        )

    def validate_antiforgery[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var headers: List[HttpHeader],
    ) -> Effect[Bool, IdentityError, R] where (
        Self.Policies & POL_BROWSER_CSRF
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_BROWSER_CSRF) != UInt32(
            0
        ), "validate_antiforgery requires POL_BROWSER_CSRF"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[Bool, _extract_bool, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_VALIDATE_ANTIFORGERY,
                self.raw_handle(),
                owner_keepalive=ka^,
                headers=headers^,
                init_error=err^,
            ),
        )

    # ---- Authorization Grants (`authorize_once`) & Admin Workflows (CAP_ADMIN) ----

    def authorize_once_permission[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
        action: String,
        resource: String,
        target_kind: UInt8,
        target_id: Uuid16,
        op_kind: UInt8,
    ) -> Effect[PermissionGrant, IdentityError, R]:
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[
            PermissionGrant, _extract_permission_grant, R
        ](
            construction,
            _IdentityOpCapture(
                _ID_OP_AUTHORIZE_ONCE,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                uuid_a=target_id,
                flag_a=target_kind,
                flag_b=op_kind,
                flag_c=UInt8(0),
                str_a=action.copy(),
                str_b=resource.copy(),
                init_error=err^,
            ),
        )

    def authorize_once_scope[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
        action: String,
        resource: String,
        target_kind: UInt8,
        op_kind: UInt8,
    ) -> Effect[ScopeGrant, IdentityError, R]:
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[ScopeGrant, _extract_scope_grant, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_AUTHORIZE_ONCE,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                uuid_a=Uuid16.nil(),
                flag_a=target_kind,
                flag_b=op_kind,
                flag_c=UInt8(1),
                str_a=action.copy(),
                str_b=resource.copy(),
                init_error=err^,
            ),
        )

    def authorize_once_role[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
        action: String,
        resource: String,
        role_id: Uuid16,
        op_kind: UInt8,
    ) -> Effect[RoleGrant, IdentityError, R]:
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[RoleGrant, _extract_role_grant, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_AUTHORIZE_ONCE,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                uuid_a=role_id,
                flag_a=PERM_TARGET_ROLE,
                flag_b=op_kind,
                flag_c=UInt8(0),
                str_a=action.copy(),
                str_b=resource.copy(),
                init_error=err^,
            ),
        )

    def authorize_once_permission_recent[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var recent: RecentSelfGrant,
        action: String,
        resource: String,
        target_kind: UInt8,
        target_id: Uuid16,
        op_kind: UInt8,
    ) -> Effect[PermissionGrant, IdentityError, R]:
        """Authorize a recent-auth-gated permission grant consuming affine `RecentSelfGrant`.
        """
        var gid = recent._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[
            PermissionGrant, _extract_permission_grant, R
        ](
            construction,
            _IdentityOpCapture(
                _ID_OP_AUTHORIZE_ONCE_RECENT,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                uuid_a=target_id,
                flag_a=target_kind,
                flag_b=op_kind,
                flag_c=UInt8(0),
                str_a=action.copy(),
                str_b=resource.copy(),
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def authorize_once_scope_recent[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var recent: RecentSelfGrant,
        action: String,
        resource: String,
        target_kind: UInt8,
        op_kind: UInt8,
    ) -> Effect[ScopeGrant, IdentityError, R]:
        """Authorize a recent-auth-gated scope grant consuming affine `RecentSelfGrant`.
        """
        var gid = recent._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[ScopeGrant, _extract_scope_grant, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_AUTHORIZE_ONCE_RECENT,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                uuid_a=Uuid16.nil(),
                flag_a=target_kind,
                flag_b=op_kind,
                flag_c=UInt8(1),
                str_a=action.copy(),
                str_b=resource.copy(),
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def authorize_once_role_recent[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var recent: RecentSelfGrant,
        action: String,
        resource: String,
        role_id: Uuid16,
        op_kind: UInt8,
    ) -> Effect[RoleGrant, IdentityError, R]:
        """Authorize a recent-auth-gated role grant consuming affine `RecentSelfGrant`.
        """
        var gid = recent._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[RoleGrant, _extract_role_grant, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_AUTHORIZE_ONCE_RECENT,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                uuid_a=role_id,
                flag_a=PERM_TARGET_ROLE,
                flag_b=op_kind,
                flag_c=UInt8(0),
                str_a=action.copy(),
                str_b=resource.copy(),
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def authorize_policy[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
        var requirements: List[AuthRequirement],
    ) -> Effect[Bool, IdentityError, R]:
        """Evaluate a live DB `RoleClaimAuthorizationPolicy` (including `effect_identity_role_claims`) for `actor`.
        """
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[Bool, _extract_bool, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_AUTHORIZE_POLICY,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                auth_reqs=requirements^,
                init_error=err^,
            ),
        )

    def create_role[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: PermissionGrant,
        role_name: String,
    ) -> Effect[RoleView, IdentityError, R] where (
        Self.Caps & CAP_ADMIN
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_ADMIN) != UInt32(
            0
        ), "create_role requires CAP_ADMIN"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[RoleView, _extract_role_view, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_CREATE_ROLE,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                str_a=role_name.copy(),
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def rename_role[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RoleGrant,
        new_name: String,
    ) -> Effect[RoleView, IdentityError, R] where (
        Self.Caps & CAP_ADMIN
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_ADMIN) != UInt32(
            0
        ), "rename_role requires CAP_ADMIN"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[RoleView, _extract_role_view, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_RENAME_ROLE,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                str_a=new_name.copy(),
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def delete_role[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RoleGrant,
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Caps & CAP_ADMIN
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_ADMIN) != UInt32(
            0
        ), "delete_role requires CAP_ADMIN"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_DELETE_ROLE,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def add_role_claim[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RoleGrant,
        claim_type: String,
        claim_value: String,
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Caps & CAP_ADMIN
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_ADMIN) != UInt32(
            0
        ), "add_role_claim requires CAP_ADMIN"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_MUTATE_ROLE_CLAIM,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                flag_a=UInt8(1),
                str_a=claim_type.copy(),
                str_b=claim_value.copy(),
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def remove_role_claim[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RoleGrant,
        claim_type: String,
        claim_value: String,
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Caps & CAP_ADMIN
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_ADMIN) != UInt32(
            0
        ), "remove_role_claim requires CAP_ADMIN"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_MUTATE_ROLE_CLAIM,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                flag_a=UInt8(0),
                str_a=claim_type.copy(),
                str_b=claim_value.copy(),
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def admin_assign_role[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: PermissionGrant,
        target_user: Uuid16,
        role_name: String,
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Caps & CAP_ADMIN
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_ADMIN) != UInt32(
            0
        ), "admin_assign_role requires CAP_ADMIN"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_MUTATE_ACCOUNT_ROLE,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                uuid_a=target_user,
                flag_a=UInt8(1),
                str_a=role_name.copy(),
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def admin_remove_role[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: PermissionGrant,
        target_user: Uuid16,
        role_name: String,
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Caps & CAP_ADMIN
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_ADMIN) != UInt32(
            0
        ), "admin_remove_role requires CAP_ADMIN"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_MUTATE_ACCOUNT_ROLE,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                uuid_a=target_user,
                flag_a=UInt8(0),
                str_a=role_name.copy(),
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def admin_add_user_claim[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: PermissionGrant,
        target_user: Uuid16,
        claim_type: String,
        claim_value: String,
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Caps & CAP_ADMIN
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_ADMIN) != UInt32(
            0
        ), "admin_add_user_claim requires CAP_ADMIN"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_MUTATE_USER_CLAIM,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                uuid_a=target_user,
                flag_a=UInt8(1),
                str_a=claim_type.copy(),
                str_b=claim_value.copy(),
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def admin_remove_user_claim[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: PermissionGrant,
        target_user: Uuid16,
        claim_type: String,
        claim_value: String,
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Caps & CAP_ADMIN
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_ADMIN) != UInt32(
            0
        ), "admin_remove_user_claim requires CAP_ADMIN"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_MUTATE_USER_CLAIM,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                uuid_a=target_user,
                flag_a=UInt8(0),
                str_a=claim_type.copy(),
                str_b=claim_value.copy(),
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def accounts_page[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var scope: ScopeGrant,
        limit: UInt16,
    ) -> Effect[PageListing, IdentityError, R] where (
        Self.Caps & CAP_ADMIN
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_ADMIN) != UInt32(
            0
        ), "accounts_page requires CAP_ADMIN"
        var gid = scope._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[PageListing, _extract_page_listing, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_ACCOUNTS_PAGE,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                count_u64=UInt64(limit),
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    def roles_page[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var scope: ScopeGrant,
        limit: UInt16,
    ) -> Effect[PageListing, IdentityError, R] where (
        Self.Caps & CAP_ADMIN
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_ADMIN) != UInt32(
            0
        ), "roles_page requires CAP_ADMIN"
        var gid = scope._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[PageListing, _extract_page_listing, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_ROLES_PAGE,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                count_u64=UInt64(limit),
                init_error=err^,
                owns_grant_a=True,
            ),
        )

    # ---- MFA / TOTP Authenticator & Recovery Codes (POL_MFA) ----

    def reset_authenticator[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RecentSelfGrant,
    ) -> Effect[SecretBytes, IdentityError, R] where (
        Self.Policies & POL_MFA
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_MFA) != UInt32(
            0
        ), "reset_authenticator requires POL_MFA"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[SecretBytes, _extract_secret, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_RESET_AUTHENTICATOR,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                init_error=err^,
            ),
        )

    def enable_authenticator[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RecentSelfGrant,
        code: String,
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Policies & POL_MFA
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_MFA) != UInt32(
            0
        ), "enable_authenticator requires POL_MFA"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_ENABLE_AUTHENTICATOR,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                str_a=code.copy(),
                init_error=err^,
            ),
        )

    def disable_two_factor[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RecentSelfGrant,
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Policies & POL_MFA
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_MFA) != UInt32(
            0
        ), "disable_two_factor requires POL_MFA"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_DISABLE_TWO_FACTOR,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                init_error=err^,
            ),
        )

    def regenerate_recovery_codes[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RecentSelfGrant,
        count: Int,
    ) -> Effect[SecretBytes, IdentityError, R] where (
        Self.Policies & POL_MFA
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_MFA) != UInt32(
            0
        ), "regenerate_recovery_codes requires POL_MFA"
        var err: Optional[IdentityError] = None
        var count_u64 = UInt64(0)
        var gid = UInt64(0)
        if count <= 0:
            err = Optional[IdentityError](IdentityError.configuration())
        else:
            count_u64 = UInt64(count)
            gid = grant._consume_id()
        var ka = self._clone_owner(err)
        return _make_identity_effect[SecretBytes, _extract_secret, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_REGEN_RECOVERY_CODES,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                count_u64=count_u64,
                init_error=err^,
            ),
        )

    def complete_authenticator[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var pending: PendingLoginGrant,
        code: String,
        persistent: Bool = False,
    ) -> Effect[LoginResult, IdentityError, R] where (
        Self.Policies & POL_MFA
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_MFA) != UInt32(
            0
        ), "complete_authenticator requires POL_MFA"
        var gid = pending._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[LoginResult, _extract_login, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_COMPLETE_AUTHENTICATOR,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                flag_a=UInt8(1) if persistent else UInt8(0),
                str_a=code.copy(),
                init_error=err^,
            ),
        )

    def complete_recovery_code[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var pending: PendingLoginGrant,
        var recovery_code: SecretBytes,
        persistent: Bool = False,
    ) -> Effect[LoginResult, IdentityError, R] where (
        Self.Policies & POL_MFA
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_MFA) != UInt32(
            0
        ), "complete_recovery_code requires POL_MFA"
        var gid = pending._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[LoginResult, _extract_login, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_COMPLETE_RECOVERY_CODE,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                flag_a=UInt8(1) if persistent else UInt8(0),
                sec_a=recovery_code^,
                init_error=err^,
            ),
        )

    def retain_pending_browser[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var pending: PendingLoginGrant,
        var headers: List[HttpHeader],
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Policies & POL_MFA
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_MFA) != UInt32(
            0
        ), "retain_pending_browser requires POL_MFA"
        var gid = pending._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_RETAIN_PENDING_BROWSER,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                headers=headers^,
                init_error=err^,
            ),
        )

    def resume_pending_browser[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var headers: List[HttpHeader],
    ) -> Effect[Optional[PendingLoginGrant], IdentityError, R] where (
        Self.Policies & POL_MFA
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_MFA) != UInt32(
            0
        ), "resume_pending_browser requires POL_MFA"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[
            Optional[PendingLoginGrant], _extract_opt_pending, R
        ](
            construction,
            _IdentityOpCapture(
                _ID_OP_RESUME_PENDING_BROWSER,
                self.raw_handle(),
                owner_keepalive=ka^,
                headers=headers^,
                init_error=err^,
            ),
        )

    # ---- Passkeys (POL_PASSKEYS) ----

    def begin_passkey_enrollment[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RecentSelfGrant,
        origin: String = String(""),
    ) -> Effect[EnrollmentGrant, IdentityError, R] where (
        Self.Policies & POL_PASSKEYS
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_PASSKEYS) != UInt32(
            0
        ), "begin_passkey_enrollment requires POL_PASSKEYS"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[
            EnrollmentGrant, _extract_enrollment_grant, R
        ](
            construction,
            _IdentityOpCapture(
                _ID_OP_BEGIN_PASSKEY_ENROLL,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                str_a=origin.copy(),
                init_error=err^,
            ),
        )

    def enroll_passkey[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: EnrollmentGrant,
        response_json: String,
        name: String = String(""),
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Policies & POL_PASSKEYS
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_PASSKEYS) != UInt32(
            0
        ), "enroll_passkey requires POL_PASSKEYS"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_ENROLL_PASSKEY,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                str_a=response_json.copy(),
                str_b=name.copy(),
                init_error=err^,
            ),
        )

    def passkey_login_options[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        origin: String = String(""),
    ) -> Effect[String, IdentityError, R] where (
        Self.Policies & POL_PASSKEYS
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_PASSKEYS) != UInt32(
            0
        ), "passkey_login_options requires POL_PASSKEYS"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[String, _extract_string, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_PASSKEY_LOGIN_OPTS,
                self.raw_handle(),
                owner_keepalive=ka^,
                str_a=origin.copy(),
                init_error=err^,
            ),
        )

    def verify_passkey[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        response_json: String,
    ) -> Effect[LoginResult, IdentityError, R] where (
        Self.Policies & POL_PASSKEYS
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_PASSKEYS) != UInt32(
            0
        ), "verify_passkey requires POL_PASSKEYS"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[LoginResult, _extract_login, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_PASSKEY_LOGIN,
                self.raw_handle(),
                owner_keepalive=ka^,
                str_a=response_json.copy(),
                init_error=err^,
            ),
        )

    def remove_passkey[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RecentSelfGrant,
        var credential_id: List[UInt8],
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Policies & POL_PASSKEYS
    ) != UInt32(
        0
    ):
        comptime assert (Self.Policies & POL_PASSKEYS) != UInt32(
            0
        ), "remove_passkey requires POL_PASSKEYS"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_REMOVE_PASSKEY,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                bytes_a=credential_id^,
                init_error=err^,
            ),
        )

    # ---- External Identity (CAP_EXTERNAL) ----

    def verify_external[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        provider: String,
        provider_key: String,
        display_name: String,
        var proof_secret: SecretBytes,
    ) -> Effect[Optional[VerifiedExternalGrant], IdentityError, R] where (
        Self.Caps & CAP_EXTERNAL
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_EXTERNAL) != UInt32(
            0
        ), "verify_external requires CAP_EXTERNAL"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[
            Optional[VerifiedExternalGrant], _extract_opt_external, R
        ](
            construction,
            _IdentityOpCapture(
                _ID_OP_VERIFY_EXTERNAL,
                self.raw_handle(),
                owner_keepalive=ka^,
                str_a=provider.copy(),
                str_b=provider_key.copy(),
                str_c=display_name.copy(),
                sec_a=proof_secret^,
                init_error=err^,
            ),
        )

    def external_login[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var external_grant: VerifiedExternalGrant,
        persistent: Bool = False,
    ) -> Effect[LoginResult, IdentityError, R] where (
        Self.Caps & CAP_EXTERNAL
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_EXTERNAL) != UInt32(
            0
        ), "external_login requires CAP_EXTERNAL"
        var gid = external_grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[LoginResult, _extract_login, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_EXTERNAL_LOGIN,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                flag_a=UInt8(1) if persistent else UInt8(0),
                init_error=err^,
            ),
        )

    def link_external[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var recent_grant: RecentSelfGrant,
        var external_grant: VerifiedExternalGrant,
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Caps & CAP_EXTERNAL
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_EXTERNAL) != UInt32(
            0
        ), "link_external requires CAP_EXTERNAL"
        var rid = recent_grant._consume_id()
        var eid = external_grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_LINK_EXTERNAL,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=rid,
                grant_b=eid,
                init_error=err^,
            ),
        )

    def unlink_external[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var recent_grant: RecentSelfGrant,
        provider: String,
        provider_key: String,
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Caps & CAP_EXTERNAL
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_EXTERNAL) != UInt32(
            0
        ), "unlink_external requires CAP_EXTERNAL"
        var rid = recent_grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_UNLINK_EXTERNAL,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=rid,
                str_a=provider.copy(),
                str_b=provider_key.copy(),
                init_error=err^,
            ),
        )

    # ---- Contact Verification (CAP_CONTACT) ----

    def set_email[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RecentSelfGrant,
        email: String,
    ) -> Effect[Uuid16, IdentityError, R] where (
        Self.Caps & CAP_CONTACT
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_CONTACT) != UInt32(
            0
        ), "set_email requires CAP_CONTACT"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[Uuid16, _extract_uuid, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_SET_EMAIL,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                str_a=email.copy(),
                init_error=err^,
            ),
        )

    def email_confirmation_token[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
    ) -> Effect[SecretBytes, IdentityError, R] where (
        Self.Caps & CAP_CONTACT
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_CONTACT) != UInt32(
            0
        ), "email_confirmation_token requires CAP_CONTACT"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[SecretBytes, _extract_secret, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_EMAIL_CONFIRM_TOKEN,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                init_error=err^,
            ),
        )

    def confirm_email[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        user_id: Uuid16,
        var token: SecretBytes,
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Caps & CAP_CONTACT
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_CONTACT) != UInt32(
            0
        ), "confirm_email requires CAP_CONTACT"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_CONFIRM_EMAIL,
                self.raw_handle(),
                owner_keepalive=ka^,
                uuid_a=user_id,
                sec_a=token^,
                init_error=err^,
            ),
        )

    def set_phone_number[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RecentSelfGrant,
        phone: String,
    ) -> Effect[Uuid16, IdentityError, R] where (
        Self.Caps & CAP_CONTACT
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_CONTACT) != UInt32(
            0
        ), "set_phone_number requires CAP_CONTACT"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[Uuid16, _extract_uuid, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_SET_PHONE,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                str_a=phone.copy(),
                init_error=err^,
            ),
        )

    # ---- Consent / Preferences, Snapshots, Durable Requests, Revocation & KeyRing ----

    def update_preferences[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
        key: Uuid16,
        expected_revision: Uuid16,
        var payload: List[UInt8],
    ) -> Effect[Uuid16, IdentityError, R] where (
        Self.Caps & CAP_CONSENT
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_CONSENT) != UInt32(
            0
        ), "update_preferences requires CAP_CONSENT"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[Uuid16, _extract_uuid, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_UPDATE_PREFERENCES,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                uuid_a=key,
                uuid_b=expected_revision,
                bytes_a=payload^,
                init_error=err^,
            ),
        )

    def preferences[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
        key: Uuid16,
    ) -> Effect[PreferenceDocument, IdentityError, R] where (
        Self.Caps & CAP_CONSENT
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_CONSENT) != UInt32(
            0
        ), "preferences requires CAP_CONSENT"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[
            PreferenceDocument, _extract_preference, R
        ](
            construction,
            _IdentityOpCapture(
                _ID_OP_PREFERENCES,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                uuid_a=key,
                init_error=err^,
            ),
        )

    def account_snapshot[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
    ) -> Effect[String, IdentityError, R] where (
        Self.Caps & CAP_SNAPSHOTS
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_SNAPSHOTS) != UInt32(
            0
        ), "account_snapshot requires CAP_SNAPSHOTS"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[String, _extract_string, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_ACCOUNT_SNAPSHOT,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                init_error=err^,
            ),
        )

    def delete_account[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RecentSelfGrant,
    ) -> Effect[NoneType, IdentityError, R] where (
        Self.Caps & CAP_SNAPSHOTS
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_SNAPSHOTS) != UInt32(
            0
        ), "delete_account requires CAP_SNAPSHOTS"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_DELETE_ACCOUNT,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                init_error=err^,
            ),
        )

    def deliver[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
        req_id: Uuid16,
        var payload: List[UInt8],
    ) -> Effect[Uuid16, IdentityError, R] where (
        Self.Caps & CAP_REQUESTS
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_REQUESTS) != UInt32(
            0
        ), "deliver requires CAP_REQUESTS"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[Uuid16, _extract_uuid, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_DURABLE_REQUEST,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                uuid_a=req_id,
                flag_a=DURABLE_REQUEST_DELIVERY,
                bytes_a=payload^,
                init_error=err^,
            ),
        )

    def notify[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
        req_id: Uuid16,
        var payload: List[UInt8],
    ) -> Effect[Uuid16, IdentityError, R] where (
        Self.Caps & CAP_REQUESTS
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_REQUESTS) != UInt32(
            0
        ), "notify requires CAP_REQUESTS"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[Uuid16, _extract_uuid, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_DURABLE_REQUEST,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                uuid_a=req_id,
                flag_a=DURABLE_REQUEST_NOTIFICATION,
                bytes_a=payload^,
                init_error=err^,
            ),
        )

    def request_personal_data_job[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        var grant: RecentSelfGrant,
        req_id: Uuid16,
        var payload: List[UInt8],
    ) -> Effect[Uuid16, IdentityError, R] where (
        Self.Caps & CAP_REQUESTS
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_REQUESTS) != UInt32(
            0
        ), "request_personal_data_job requires CAP_REQUESTS"
        var gid = grant._consume_id()
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[Uuid16, _extract_uuid, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_DURABLE_REQUEST,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=gid,
                uuid_a=req_id,
                flag_a=DURABLE_REQUEST_PERSONAL_DATA_JOB,
                bytes_a=payload^,
                init_error=err^,
            ),
        )

    def personal_data_job[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
        req_id: Uuid16,
    ) -> Effect[PreferenceDocument, IdentityError, R] where (
        Self.Caps & CAP_REQUESTS
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_REQUESTS) != UInt32(
            0
        ), "personal_data_job requires CAP_REQUESTS"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[
            PreferenceDocument, _extract_preference, R
        ](
            construction,
            _IdentityOpCapture(
                _ID_OP_PERSONAL_DATA_JOB,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                uuid_a=req_id,
                init_error=err^,
            ),
        )

    def update_security_stamp[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        actor: SelfGrant,
    ) -> Effect[NoneType, IdentityError, R]:
        """Rotate the user's `security_stamp`, immediately revoking all prior cookies, bearers, and grants.
        """
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[NoneType, _extract_unit, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_UPDATE_SECURITY_STAMP,
                self.raw_handle(),
                owner_keepalive=ka^,
                grant_a=actor.grant_id(),
                init_error=err^,
            ),
        )

    def rotate_keyring[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
        keyring_xml: String,
        expected_revision: Uuid16 = Uuid16.nil(),
    ) -> Effect[Uuid16, IdentityError, R] where (
        Self.Caps & CAP_KEYRING
    ) != UInt32(
        0
    ):
        comptime assert (Self.Caps & CAP_KEYRING) != UInt32(
            0
        ), "rotate_keyring requires CAP_KEYRING"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[Uuid16, _extract_uuid, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_ROTATE_KEYRING,
                self.raw_handle(),
                owner_keepalive=ka^,
                uuid_a=expected_revision,
                str_a=keyring_xml.copy(),
                init_error=err^,
            ),
        )

    def reload_keyring[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[IdentityError, R],
    ) -> Effect[
        Uuid16, IdentityError, R
    ] where (Self.Caps & CAP_KEYRING) != UInt32(0):
        comptime assert (Self.Caps & CAP_KEYRING) != UInt32(
            0
        ), "reload_keyring requires CAP_KEYRING"
        var err: Optional[IdentityError] = None
        var ka = self._clone_owner(err)
        return _make_identity_effect[Uuid16, _extract_uuid, R](
            construction,
            _IdentityOpCapture(
                _ID_OP_RELOAD_KEYRING,
                self.raw_handle(),
                owner_keepalive=ka^,
                init_error=err^,
            ),
        )
