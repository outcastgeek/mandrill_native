"""Unforgeable opaque Identity grant handles and read-only workflow results.

Mojo code CANNOT fabricate authority from raw `user_id` bytes: every grant (`SelfGrant`,
`ProtectedRequestGrant`, affine move-only `RecentSelfGrant`, `PendingLoginGrant`,
`EnrollmentGrant`, `VerifiedExternalGrant`, `PermissionGrant`, `ScopeGrant`, `RoleGrant`,
`CompletedLogin`) is minted exclusively by Rust's `GrantTable` and released automatically
via `__deinit__` when dropped or atomically consumed on sensitive workflows!
"""

from std.collections import Array
from std.ffi import c_size_t
from effect import PreparedMemory, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from .config import AuthOutcome
from .errors import IdentityError
from .ffi import (
    CIdentitySlice,
    COOKIE_AUTH_AUTHENTICATED,
    COOKIE_AUTH_MISSING,
    COOKIE_AUTH_REJECTED,
    IDENTITY_OK,
    LOGIN_OUTCOME_COMPLETED,
    LOGIN_OUTCOME_PENDING,
    LOGIN_OUTCOME_REJECTED,
    ffi_identity_grant_release,
    ffi_identity_result_destroy,
    ffi_identity_result_field,
)
from .secret import SecretBytes

comptime _ASCII_COMMA = UInt8(44)


struct Uuid16(
    Copyable, Equatable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture, Writable
):
    """Fixed 16-byte UUID value (no heap allocation)."""

    var bytes: Array[UInt8, 16]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        self.bytes = Array[UInt8, 16](fill=UInt8(0))

    def __init__(out self, var bytes: Array[UInt8, 16]):
        self.bytes = bytes^

    def __init__(out self, *, copy: Self):
        self.bytes = copy.bytes.copy()

    @staticmethod
    def nil() -> Self:
        return Self(Array[UInt8, 16](fill=UInt8(0)))

    @staticmethod
    def from_seed(a: UInt64, b: UInt64) -> Self:
        """Build a deterministic non-nil v4-shaped 16-byte UUID for tests and idempotent keys.
        """
        var arr = Array[UInt8, 16](fill=UInt8(0))
        for i in range(8):
            arr[i] = UInt8((a >> UInt64((7 - i) * 8)) & UInt64(0xFF))
            arr[8 + i] = UInt8((b >> UInt64((7 - i) * 8)) & UInt64(0xFF))
        arr[6] = (arr[6] & UInt8(0x0F)) | UInt8(0x40)
        arr[8] = (arr[8] & UInt8(0x3F)) | UInt8(0x80)
        return Self(arr^)

    def is_nil(self) -> Bool:
        for i in range(16):
            if self.bytes[i] != UInt8(0):
                return False
        return True

    def __eq__(self, other: Self) -> Bool:
        for i in range(16):
            if self.bytes[i] != other.bytes[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to[W: Writer](self, mut writer: W):
        writer.write("Uuid16(")
        for i in range(16):
            if i > 0:
                writer.write(":")
            writer.write(Int(self.bytes[i]))
        writer.write(")")


# ---------------------------------------------------------------------------
# Unforgeable Opaque Grants (move-only; private construction; Rust-owned table)
# ---------------------------------------------------------------------------


struct SelfGrant(Movable, UnsafeAuditedCapture):
    """Opaque version-bound ordinary actor grant backed by Rust `GrantTable`."""

    var _bridge: c_size_t
    var _grant_id: UInt64
    var _user_id: Uuid16
    var _owns_release: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        bridge: c_size_t,
        grant_id: UInt64,
        user_id: Uuid16,
        owns_release: Bool = True,
    ):
        self._bridge = bridge
        self._grant_id = grant_id
        self._user_id = user_id.copy()
        self._owns_release = owns_release

    def __deinit__(deinit self):
        if (
            self._owns_release
            and self._bridge != c_size_t(0)
            and self._grant_id != UInt64(0)
        ):
            ffi_identity_grant_release(self._bridge, self._grant_id)

    def user_id(self) -> Uuid16:
        return self._user_id.copy()

    def grant_id(self) -> UInt64:
        return self._grant_id

    def is_valid(self) -> Bool:
        return self._grant_id != UInt64(0)


struct ProtectedRequestGrant(Movable, UnsafeAuditedCapture):
    """Opaque CSRF-verified protected request grant minted by `selected_antiforgery_stage`.
    """

    var _bridge: c_size_t
    var _grant_id: UInt64
    var _owns_release: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        bridge: c_size_t,
        grant_id: UInt64,
        owns_release: Bool = True,
    ):
        self._bridge = bridge
        self._grant_id = grant_id
        self._owns_release = owns_release

    def __deinit__(deinit self):
        if (
            self._owns_release
            and self._bridge != c_size_t(0)
            and self._grant_id != UInt64(0)
        ):
            ffi_identity_grant_release(self._bridge, self._grant_id)

    def grant_id(self) -> UInt64:
        return self._grant_id


struct RecentSelfGrant(Movable, UnsafeAuditedCapture):
    """Affine, single-use, non-Copyable fresh authentication grant.

    Required for sensitive mutations (`change_password`, `remove_password`, `set_email`,
    `set_phone_number`, MFA enrollment, passkey enrollment, `delete_account`, personal-data jobs).
    Passing `RecentSelfGrant` to a sensitive workflow moves (`var grant: RecentSelfGrant`) and
    atomically removes it from Rust's `GrantTable`, making both compile-time AND runtime replay
    impossible.
    """

    var _bridge: c_size_t
    var _grant_id: UInt64
    var _user_id: Uuid16

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, bridge: c_size_t, grant_id: UInt64, user_id: Uuid16):
        self._bridge = bridge
        self._grant_id = grant_id
        self._user_id = user_id.copy()

    def __deinit__(deinit self):
        if self._bridge != c_size_t(0) and self._grant_id != UInt64(0):
            ffi_identity_grant_release(self._bridge, self._grant_id)

    def user_id(self) -> Uuid16:
        return self._user_id.copy()

    def _consume_id(mut self) -> UInt64:
        var gid = self._grant_id
        self._grant_id = UInt64(0)
        return gid


struct PendingLoginGrant(Movable, UnsafeAuditedCapture):
    """Affine, single-use primary authentication evidence awaiting MFA completion.
    """

    var _bridge: c_size_t
    var _grant_id: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, bridge: c_size_t, grant_id: UInt64):
        self._bridge = bridge
        self._grant_id = grant_id

    def __deinit__(deinit self):
        if self._bridge != c_size_t(0) and self._grant_id != UInt64(0):
            ffi_identity_grant_release(self._bridge, self._grant_id)

    def _consume_id(mut self) -> UInt64:
        var gid = self._grant_id
        self._grant_id = UInt64(0)
        return gid


struct EnrollmentGrant(Movable, UnsafeAuditedCapture):
    """Affine, single-use passkey enrollment ceremony grant + WebAuthn creation options JSON.
    """

    var _bridge: c_size_t
    var _grant_id: UInt64
    var options_json: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self, bridge: c_size_t, grant_id: UInt64, var options_json: String
    ):
        self._bridge = bridge
        self._grant_id = grant_id
        self.options_json = options_json^

    def __deinit__(deinit self):
        if self._bridge != c_size_t(0) and self._grant_id != UInt64(0):
            ffi_identity_grant_release(self._bridge, self._grant_id)

    def _consume_id(mut self) -> UInt64:
        var gid = self._grant_id
        self._grant_id = UInt64(0)
        return gid


struct VerifiedExternalGrant(Movable, UnsafeAuditedCapture):
    """Affine, single-use verified external identity proof."""

    var _bridge: c_size_t
    var _grant_id: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, bridge: c_size_t, grant_id: UInt64):
        self._bridge = bridge
        self._grant_id = grant_id

    def __deinit__(deinit self):
        if self._bridge != c_size_t(0) and self._grant_id != UInt64(0):
            ffi_identity_grant_release(self._bridge, self._grant_id)

    def _consume_id(mut self) -> UInt64:
        var gid = self._grant_id
        self._grant_id = UInt64(0)
        return gid


struct PermissionGrant(Movable, UnsafeAuditedCapture):
    """Affine, single-use operation-time permission grant minted by `authorize_once`.
    """

    var _bridge: c_size_t
    var _grant_id: UInt64
    var revision: Uuid16

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self, bridge: c_size_t, grant_id: UInt64, revision: Uuid16
    ):
        self._bridge = bridge
        self._grant_id = grant_id
        self.revision = revision.copy()

    def __deinit__(deinit self):
        if self._bridge != c_size_t(0) and self._grant_id != UInt64(0):
            ffi_identity_grant_release(self._bridge, self._grant_id)

    def _consume_id(mut self) -> UInt64:
        var gid = self._grant_id
        self._grant_id = UInt64(0)
        return gid


struct ScopeGrant(Movable, UnsafeAuditedCapture):
    """Affine, single-use collection visibility grant minted by `authorize_once`.
    """

    var _bridge: c_size_t
    var _grant_id: UInt64
    var revision: Uuid16

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self, bridge: c_size_t, grant_id: UInt64, revision: Uuid16
    ):
        self._bridge = bridge
        self._grant_id = grant_id
        self.revision = revision.copy()

    def __deinit__(deinit self):
        if self._bridge != c_size_t(0) and self._grant_id != UInt64(0):
            ffi_identity_grant_release(self._bridge, self._grant_id)

    def _consume_id(mut self) -> UInt64:
        var gid = self._grant_id
        self._grant_id = UInt64(0)
        return gid


struct RoleGrant(Movable, UnsafeAuditedCapture):
    """Affine, single-use role administration grant minted by `authorize_once`.
    """

    var _bridge: c_size_t
    var _grant_id: UInt64
    var revision: Uuid16

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self, bridge: c_size_t, grant_id: UInt64, revision: Uuid16
    ):
        self._bridge = bridge
        self._grant_id = grant_id
        self.revision = revision.copy()

    def __deinit__(deinit self):
        if self._bridge != c_size_t(0) and self._grant_id != UInt64(0):
            ffi_identity_grant_release(self._bridge, self._grant_id)

    def _consume_id(mut self) -> UInt64:
        var gid = self._grant_id
        self._grant_id = UInt64(0)
        return gid


union SecurityDecision(
    Copyable, Equatable, Movable, UnsafeAuditedCapture
):
    """Typed Mojo 1.3.0 security authorization decision."""

    case allow()
    case deny(IdentityError)
    case require_recent()

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def is_allowed(self) -> Bool:
        if case Self.allow() = self:
            return True
        return False

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        match self:
            case Self.allow():
                if case Self.allow() = other:
                    return True
                return False
            case Self.deny(e1):
                if case Self.deny(e2) = other:
                    return e1 == e2
                return False
            case Self.require_recent():
                if case Self.require_recent() = other:
                    return True
                return False


struct IdentityBootstrapHandle(
    Movable,
    UnsafeAuditedCapture,
    not Deinitable else (
        "IdentityBootstrapHandle must be consumed via apply_bootstrap() or"
        " discard()"
    ),
):
    """Linear single-use startup bootstrap handle acquired at most once before sealing.

    Cannot be copied or silently dropped; must be consumed by `apply_bootstrap(...)`
    or explicitly discarded via `discard()`.
    """

    var _bridge: c_size_t
    var _grant_id: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, bridge: c_size_t, grant_id: UInt64):
        self._bridge = bridge
        self._grant_id = grant_id

    def discard(deinit self):
        """Explicitly release an unused bootstrap handle without seeding."""
        if self._bridge != c_size_t(0) and self._grant_id != UInt64(0):
            ffi_identity_grant_release(self._bridge, self._grant_id)

    def _consume_id(deinit self) -> UInt64:
        return self._grant_id


struct CompletedLogin(
    Movable,
    UnsafeAuditedCapture,
    not Deinitable else (
        "CompletedLogin must be consumed via sign_in_cookie(), issue_bearer(),"
        " store_session(), split_completed_login(), remember(), or discard()"
    ),
):
    """Linear completed authentication proof consumable exactly once.

    Cannot be forged from raw user IDs and cannot be abandoned unconsumed.
    """

    var _bridge: c_size_t
    var _grant_id: UInt64
    var _user_id: Uuid16

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, bridge: c_size_t, grant_id: UInt64, user_id: Uuid16):
        self._bridge = bridge
        self._grant_id = grant_id
        self._user_id = user_id.copy()

    def user_id(self) -> Uuid16:
        return self._user_id.copy()

    def discard(deinit self):
        """Explicitly discard an unused `CompletedLogin`, releasing its Rust grant slot.
        """
        if self._bridge != c_size_t(0) and self._grant_id != UInt64(0):
            ffi_identity_grant_release(self._bridge, self._grant_id)

    def _consume_id(deinit self) -> UInt64:
        return self._grant_id


# ---------------------------------------------------------------------------
# Typed Workflow Outcomes & Result Structs
# ---------------------------------------------------------------------------


struct RegisteredAccount(Copyable, Movable, UnsafeAuditedCapture):
    var user_id: Uuid16
    var username: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, user_id: Uuid16, var username: String):
        self.user_id = user_id.copy()
        self.username = username^

    def __init__(out self, *, copy: Self):
        self.user_id = copy.user_id.copy()
        self.username = copy.username.copy()


struct LoginResult(Movable, UnsafeAuditedCapture):
    """Typed login outcome holding either a takeable linear `CompletedLogin`, `PendingLoginGrant`, or rejection.
    """

    var kind: UInt8
    var _bridge: c_size_t
    var _completed_grant_id: UInt64
    var pending: Optional[PendingLoginGrant]
    var user_id: Uuid16

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        kind: UInt8,
        bridge: c_size_t,
        completed_grant_id: UInt64,
        var pending: Optional[PendingLoginGrant],
        user_id: Uuid16,
    ):
        self.kind = kind
        self._bridge = bridge
        self._completed_grant_id = completed_grant_id
        self.pending = pending^
        self.user_id = user_id.copy()

    def __deinit__(deinit self):
        if self._bridge != c_size_t(0) and self._completed_grant_id != UInt64(0):
            ffi_identity_grant_release(self._bridge, self._completed_grant_id)

    def outcome(self) -> AuthOutcome:
        if self.is_completed():
            return AuthOutcome.completed
        if self.is_pending():
            return AuthOutcome.pending
        if self.is_rejected():
            return AuthOutcome.rejected
        return AuthOutcome.missing

    def is_completed(self) -> Bool:
        return (
            self.kind == LOGIN_OUTCOME_COMPLETED
            and self._completed_grant_id != UInt64(0)
        )

    def is_pending(self) -> Bool:
        return self.kind == LOGIN_OUTCOME_PENDING and Bool(self.pending)

    def is_rejected(self) -> Bool:
        return self.kind == LOGIN_OUTCOME_REJECTED

    def take_completed(mut self) -> CompletedLogin:
        """Extract the linear `CompletedLogin` handle (caller MUST consume or discard it).
        """
        var gid = self._completed_grant_id
        self._completed_grant_id = UInt64(0)
        return CompletedLogin(self._bridge, gid, self.user_id)

    def take_pending(mut self) -> PendingLoginGrant:
        return self.pending.take()


struct SplitGrants(Movable, UnsafeAuditedCapture):
    """Ordinary `SelfGrant` + affine single-use `RecentSelfGrant` extracted from a `CompletedLogin`.
    """

    var actor: SelfGrant
    var recent: RecentSelfGrant

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var actor: SelfGrant, var recent: RecentSelfGrant):
        self.actor = actor^
        self.recent = recent^

    def into_parts(deinit self) -> Tuple[SelfGrant, RecentSelfGrant]:
        return (self.actor^, self.recent^)


struct CookieSignInResult(Movable, UnsafeAuditedCapture):
    var actor: SelfGrant
    var set_cookie_header: SecretBytes

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self, var actor: SelfGrant, var set_cookie_header: SecretBytes
    ):
        self.actor = actor^
        self.set_cookie_header = set_cookie_header^


struct CookieAuthResult(Movable, UnsafeAuditedCapture):
    var kind: UInt8
    var actor: Optional[SelfGrant]
    var renewal_or_removal_cookie: Optional[SecretBytes]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        kind: UInt8,
        var actor: Optional[SelfGrant],
        var renewal_or_removal_cookie: Optional[SecretBytes],
    ):
        self.kind = kind
        self.actor = actor^
        self.renewal_or_removal_cookie = renewal_or_removal_cookie^

    def outcome(self) -> AuthOutcome:
        if self.is_authenticated():
            return AuthOutcome.completed
        if self.is_rejected():
            return AuthOutcome.rejected
        return AuthOutcome.missing

    def is_authenticated(self) -> Bool:
        return self.kind == COOKIE_AUTH_AUTHENTICATED and Bool(self.actor)

    def is_missing(self) -> Bool:
        return self.kind == COOKIE_AUTH_MISSING

    def is_rejected(self) -> Bool:
        return self.kind == COOKIE_AUTH_REJECTED


struct BearerTokens(Movable, UnsafeAuditedCapture):
    var actor: SelfGrant
    var access_token: SecretBytes
    var refresh_token: SecretBytes
    var expires_in_secs: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var actor: SelfGrant,
        var access_token: SecretBytes,
        var refresh_token: SecretBytes,
        expires_in_secs: UInt64,
    ):
        self.actor = actor^
        self.access_token = access_token^
        self.refresh_token = refresh_token^
        self.expires_in_secs = expires_in_secs

    def into_refresh_token(deinit self) -> SecretBytes:
        _ = self.actor^
        _ = self.access_token^
        return self.refresh_token^


struct StoredSessionResult(Movable, UnsafeAuditedCapture):
    var actor: SelfGrant
    var revision: Uuid16

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var actor: SelfGrant, revision: Uuid16):
        self.actor = actor^
        self.revision = revision.copy()


struct AntiforgeryBundle(Movable, UnsafeAuditedCapture):
    var token: SecretBytes
    var set_cookie_header: SecretBytes
    var response_json: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var token: SecretBytes,
        var set_cookie_header: SecretBytes,
        var response_json: String,
    ):
        self.token = token^
        self.set_cookie_header = set_cookie_header^
        self.response_json = response_json^


struct AccountSummary(Copyable, Movable, UnsafeAuditedCapture):
    var user_id: Uuid16
    var username: String
    var email: String
    var phone_number: String
    var metadata_json: String
    var two_factor_enabled: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        user_id: Uuid16,
        var username: String,
        var email: String,
        var phone_number: String,
        var metadata_json: String,
        two_factor_enabled: Bool,
    ):
        self.user_id = user_id.copy()
        self.username = username^
        self.email = email^
        self.phone_number = phone_number^
        self.metadata_json = metadata_json^
        self.two_factor_enabled = two_factor_enabled

    def __init__(out self, *, copy: Self):
        self.user_id = copy.user_id.copy()
        self.username = copy.username.copy()
        self.email = copy.email.copy()
        self.phone_number = copy.phone_number.copy()
        self.metadata_json = copy.metadata_json.copy()
        self.two_factor_enabled = copy.two_factor_enabled


struct RoleView(Copyable, Movable, UnsafeAuditedCapture):
    var role_id: Uuid16
    var name: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, role_id: Uuid16, var name: String):
        self.role_id = role_id.copy()
        self.name = name^

    def __init__(out self, *, copy: Self):
        self.role_id = copy.role_id.copy()
        self.name = copy.name.copy()


struct PageListing(Copyable, Movable, UnsafeAuditedCapture):
    var count: UInt64
    var names_csv: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, count: UInt64, var names_csv: String):
        self.count = count
        self.names_csv = names_csv^

    def __init__(out self, *, copy: Self):
        self.count = copy.count
        self.names_csv = copy.names_csv.copy()


struct PreferenceDocument(Copyable, Movable, UnsafeAuditedCapture):
    var present: Bool
    var revision: Uuid16
    var payload: List[UInt8]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self, present: Bool, revision: Uuid16, var payload: List[UInt8]
    ):
        self.present = present
        self.revision = revision.copy()
        self.payload = payload^

    def __init__(out self, *, copy: Self):
        self.present = copy.present
        self.revision = copy.revision.copy()
        self.payload = copy.payload.copy()


struct ScopeIdentityGrant(Copyable, Movable, UnsafeAuditedCapture):
    """Read-only claims metadata + opaque unforgeable `grant_id` projected via `EXT_IDENTITY_GRANT`.

    The underlying `ScopeBundle` in Rust's `GrantTable` is valid strictly for the lifetime
    of the enclosing ASGI HTTP request and is automatically reclaimed by `ScopeGrantDropGuard`
    when the request completes.
    """

    var user_id: Uuid16
    var authenticated: Bool
    var csrf_verified: Bool
    var has_protected_grant: Bool
    var grant_id: UInt64
    var username: String
    var roles_csv: String
    var permissions_csv: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        user_id: Uuid16,
        authenticated: Bool,
        csrf_verified: Bool,
        has_protected_grant: Bool,
        grant_id: UInt64,
        var username: String,
        var roles_csv: String,
        var permissions_csv: String,
    ):
        self.user_id = user_id.copy()
        self.authenticated = authenticated
        self.csrf_verified = csrf_verified
        self.has_protected_grant = has_protected_grant
        self.grant_id = grant_id
        self.username = username^
        self.roles_csv = roles_csv^
        self.permissions_csv = permissions_csv^

    def __init__(out self, *, copy: Self):
        self.user_id = copy.user_id.copy()
        self.authenticated = copy.authenticated
        self.csrf_verified = copy.csrf_verified
        self.has_protected_grant = copy.has_protected_grant
        self.grant_id = copy.grant_id
        self.username = copy.username.copy()
        self.roles_csv = copy.roles_csv.copy()
        self.permissions_csv = copy.permissions_csv.copy()

    def borrow_self_grant(self, bridge_handle: c_size_t) -> SelfGrant:
        """Obtain a request-scoped non-owning `SelfGrant` reference backed by `EXT_IDENTITY_GRANT`.

        Does not duplicate ownership; the ASGI `ScopeGrantDropGuard` owns release at request teardown.
        """
        return SelfGrant(
            bridge_handle, self.grant_id, self.user_id, owns_release=False
        )

    def has_role(self, expected: StaticString) -> Bool:
        return _csv_contains(self.roles_csv, String(expected))

    def has_permission(self, expected: StaticString) -> Bool:
        return _csv_contains(self.permissions_csv, String(expected))

    def has_protected_request_grant(self) -> Bool:
        """Return True iff Rust `selected_antiforgery_stage` minted a verified `ProtectedRequestGrant`.
        """
        return self.has_protected_grant and self.csrf_verified


def _csv_contains(csv: String, expected: String) -> Bool:
    var hay = csv.as_bytes()
    var needle = expected.as_bytes()
    var n_len = len(needle)
    if n_len == 0 or len(hay) == 0:
        return False
    var start = 0
    for i in range(len(hay) + 1):
        var at_end = i == len(hay)
        var is_sep = False
        if not at_end:
            is_sep = hay[i] == _ASCII_COMMA
        if at_end or is_sep:
            if i - start == n_len:
                var eq = True
                for j in range(n_len):
                    if hay[start + j] != needle[j]:
                        eq = False
                        break
                if eq:
                    return True
            start = i + 1
    return False


def _read_result_field_string(result_handle: c_size_t, index: Int) -> String:
    if result_handle == c_size_t(0):
        return String("")
    var sl = CIdentitySlice.empty()
    _ = ffi_identity_result_field(result_handle, c_size_t(index), sl)
    return sl.to_string()


def _read_result_field_secret(
    result_handle: c_size_t, index: Int, control_mem: PreparedMemory
) raises IdentityError -> SecretBytes:
    if result_handle == c_size_t(0):
        return SecretBytes()
    var sl = CIdentitySlice.empty()
    var st = ffi_identity_result_field(result_handle, c_size_t(index), sl)
    if st != IDENTITY_OK:
        raise IdentityError.from_status(st)
    if sl.data == c_size_t(0) or sl.len == c_size_t(0):
        return SecretBytes()
    var ptr = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
        unsafe_from_address=Int(sl.data)
    )
    var sp = Span[UInt8, ImmUnsafeUntrackedOrigin](unsafe_ptr=ptr, length=Int(sl.len))
    try:
        var alloc = RegionAllocator(control_mem)
        return SecretBytes.from_region(alloc, sp)
    except err:
        raise IdentityError.from_memory(err)


def _read_result_field_bytes(
    result_handle: c_size_t, index: Int
) -> List[UInt8]:
    if result_handle == c_size_t(0):
        return List[UInt8]()
    var sl = CIdentitySlice.empty()
    _ = ffi_identity_result_field(result_handle, c_size_t(index), sl)
    return sl.to_bytes()


def _destroy_result(result_handle: c_size_t):
    if result_handle != c_size_t(0):
        ffi_identity_result_destroy(result_handle)
