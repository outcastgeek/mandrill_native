"""Effectful Pyramid 2.0 `MerSecurityPolicy` trait, `MerAuthHeaders`, `MerPermissionResult`,
`MerIdentity`, and built-in `AllowAllSecurityPolicy` / `DenyAllSecurityPolicy` for
`@mpkgs/mer` (`mer.security.policy`).

Mirrors `pyramid.security` (`ISecurityPolicy` with ALL 5 methods: `identity`,
`authenticated_userid`, `permits`, `remember`, `forget`, plus `Allowed`, `Denied`,
`NO_PERMISSION_REQUIRED`) strictly in `Effect[A, E, R]` with ZERO plaintext cookie
shortcuts, ZERO thread-locals, and ZERO fail-open defaults.
"""

from effect import Effect, HasMemory
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from ..acl import MerAclAce
from ..config import (
    HasMerRequest,
    NO_PERMISSION_REQUIRED,
    env_succeed,
)
from ..http import MerError, MerRequest, MerResponse, MerResponseDraft
from ..identity_types import (
    MerIdentity,
    MerPermissionResult,
    ROLE_PRINCIPAL_PREFIX,
    _str_list_append_unique,
    _str_list_contains,
    _str_list_eq,
)


# ---------------------------------------------------------------------------
# 1. Effectful Auth Headers Carrier (`MerAuthHeaders`)
# ---------------------------------------------------------------------------


struct MerAuthHeaders(Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable):
    """Auth response headers returned by effectful `MerSecurityPolicy.remember` / `forget`.

    Carries Data-Protection-keyring `Set-Cookie` directives from `identity_rs` (never
    unsigned plaintext cookies!) plus an optional newly minted CSRF token.
    """

    var set_cookie_headers: List[String]
    var csrf_token: Optional[String]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var set_cookie_headers: List[String] = List[String](),
        var csrf_token: Optional[String] = None,
    ):
        self.set_cookie_headers = set_cookie_headers^
        self.csrf_token = csrf_token^

    def __init__(out self, *, copy: Self):
        self.set_cookie_headers = copy.set_cookie_headers.copy()
        var tok: Optional[String] = None
        if case .some(ref t) = copy.csrf_token:
            tok = t.copy()
        self.csrf_token = tok^

    def add_set_cookie(mut self, header_value: String):
        if header_value.byte_length() > 0:
            self.set_cookie_headers.append(header_value.copy())

    def apply_to(self, var resp: MerResponse) -> MerResponse:
        """Append all `Set-Cookie` headers onto `resp` (preserving multiple directives)."""
        var out = resp^
        for i in range(len(self.set_cookie_headers)):
            out = out^.add_header(
                String("set-cookie"), self.set_cookie_headers[i].copy()
            )
        return out^

    def apply_to_draft(self, mut draft: MerResponseDraft):
        """Stage all `Set-Cookie` headers onto `req.response` draft."""
        for i in range(len(self.set_cookie_headers)):
            draft.add_header(
                String("set-cookie"), self.set_cookie_headers[i].copy()
            )

    def header_count(self) -> Int:
        return len(self.set_cookie_headers)

    def __eq__(self, other: Self) -> Bool:
        if not _str_list_eq(self.set_cookie_headers, other.set_cookie_headers):
            return False
        if case .some(ref a) = self.csrf_token:
            if case .some(ref b) = other.csrf_token:
                return a == b
            return False
        return not Bool(other.csrf_token)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerAuthHeaders(set_cookies=",
            len(self.set_cookie_headers),
            ", has_csrf=",
            Bool(self.csrf_token),
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 2. Effectful Pyramid 2.0 Security Policy Trait (`MerSecurityPolicy`)
# ---------------------------------------------------------------------------


trait MerSecurityPolicy:
    """Faithful Pyramid 2.0 `ISecurityPolicy` contract in `Effect[A, E, R]`.

    Preserves all 5 Pyramid methods (`identity`, `authenticated_userid`, `permits`,
    `remember`, `forget`) with linear/typed `RememberCredential` (`CompletedLogin` for
    `effect_server_identity`) so insecure plaintext cookie remembers are unrepresentable.
    """

    comptime Err: Movable & Deinitable
    comptime Env: HasMerRequest & Deinitable
    comptime RememberCredential: Movable

    @staticmethod
    def identity(req: MerRequest) -> MerIdentity:
        ...

    @staticmethod
    def authenticated_userid(req: MerRequest) -> Optional[String]:
        ...

    @staticmethod
    def permits(
        mut env: Self.Env,
        acl_lineage: List[List[MerAclAce]],
        permission: String,
    ) -> Effect[MerPermissionResult, MerError[Self.Err], Self.Env]:
        ...

    @staticmethod
    def remember(
        mut env: Self.Env,
        var credential: Self.RememberCredential,
    ) -> Effect[MerAuthHeaders, MerError[Self.Err], Self.Env]:
        ...

    @staticmethod
    def forget(
        mut env: Self.Env,
    ) -> Effect[MerAuthHeaders, MerError[Self.Err], Self.Env]:
        ...


# ---------------------------------------------------------------------------
# 3. Built-In Baseline Policies (`AllowAllSecurityPolicy`, `DenyAllSecurityPolicy`)
# ---------------------------------------------------------------------------


struct AllowAllSecurityPolicy[
    E: Movable & Deinitable, R: HasMerRequest & Deinitable
](
    Copyable,
    Defaultable,
    ImplicitlyCopyable,
    MerSecurityPolicy,
    Movable,
    UnsafeAuditedCapture,
):
    """Permissive security policy permitting every permission check (for open apps/tests)."""

    comptime Err = Self.E
    comptime Env = Self.R
    comptime RememberCredential = NoneType

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.R]()

    def __init__(out self):
        pass

    @staticmethod
    def identity(req: MerRequest) -> MerIdentity:
        return req.identity()

    @staticmethod
    def authenticated_userid(req: MerRequest) -> Optional[String]:
        return req.authenticated_userid()

    @staticmethod
    def permits(
        mut env: Self.Env,
        acl_lineage: List[List[MerAclAce]],
        permission: String,
    ) -> Effect[MerPermissionResult, MerError[Self.Err], Self.Env]:
        _ = acl_lineage
        return env_succeed[MerPermissionResult, Self.Err, Self.Env](
            env,
            MerPermissionResult.Allowed(
                String("AllowAllSecurityPolicy: permitted permission '")
                + permission
                + String("'")
            ),
        )

    @staticmethod
    def remember(
        mut env: Self.Env,
        var credential: Self.RememberCredential,
    ) -> Effect[MerAuthHeaders, MerError[Self.Err], Self.Env]:
        _ = credential
        return env_succeed[MerAuthHeaders, Self.Err, Self.Env](
            env, MerAuthHeaders()
        )

    @staticmethod
    def forget(
        mut env: Self.Env,
    ) -> Effect[MerAuthHeaders, MerError[Self.Err], Self.Env]:
        return env_succeed[MerAuthHeaders, Self.Err, Self.Env](
            env, MerAuthHeaders()
        )


struct DenyAllSecurityPolicy[
    E: Movable & Deinitable, R: HasMerRequest & Deinitable
](
    Copyable,
    Defaultable,
    ImplicitlyCopyable,
    MerSecurityPolicy,
    Movable,
    UnsafeAuditedCapture,
):
    """Fail-closed security policy rejecting every authentication and permission check."""

    comptime Err = Self.E
    comptime Env = Self.R
    comptime RememberCredential = NoneType

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.R]()

    def __init__(out self):
        pass

    @staticmethod
    def identity(req: MerRequest) -> MerIdentity:
        _ = req.is_live()
        return MerIdentity.anonymous()

    @staticmethod
    def authenticated_userid(req: MerRequest) -> Optional[String]:
        _ = req.is_live()
        return None

    @staticmethod
    def permits(
        mut env: Self.Env,
        acl_lineage: List[List[MerAclAce]],
        permission: String,
    ) -> Effect[MerPermissionResult, MerError[Self.Err], Self.Env]:
        _ = acl_lineage
        return env_succeed[MerPermissionResult, Self.Err, Self.Env](
            env,
            MerPermissionResult.Denied(
                String("DenyAllSecurityPolicy: denied permission '")
                + permission
                + String("'")
            ),
        )

    @staticmethod
    def remember(
        mut env: Self.Env,
        var credential: Self.RememberCredential,
    ) -> Effect[MerAuthHeaders, MerError[Self.Err], Self.Env]:
        _ = credential
        return env_succeed[MerAuthHeaders, Self.Err, Self.Env](
            env, MerAuthHeaders()
        )

    @staticmethod
    def forget(
        mut env: Self.Env,
    ) -> Effect[MerAuthHeaders, MerError[Self.Err], Self.Env]:
        return env_succeed[MerAuthHeaders, Self.Err, Self.Env](
            env, MerAuthHeaders()
        )
