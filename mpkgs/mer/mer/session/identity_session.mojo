"""Direct bridge between `MerSession` and `mpkgs/effect_server_identity` (`IdentitySessionBridge`).

Zero duplicate session stores: projects authenticated principal identity and antiforgery
CSRF tokens directly from `effect_server_identity`'s `ScopeIdentityGrant`, `StoredSessionResult`,
and `AntiforgeryBundle` onto `MerSession` and `MerResponse`.
"""

from effect.core.capture import UnsafeAuditedCapture
from effect_server_identity import (
    AntiforgeryBundle,
    ScopeIdentityGrant,
    StoredSessionResult,
)
from ..http import MerHeader, MerRequest, MerResponse
from ..security import (
    CsrfCheckOutcome,
    DefaultCsrfOptions,
    constant_time_str_eq,
    format_uuid16_rfc4122,
    verify_csrf_token,
)
from .session import MerSession, MerSessionFactory, MerSessionFactory


def _grant_principal_id(grant: ScopeIdentityGrant) -> Optional[String]:
    if not grant.authenticated:
        return None
    if grant.username.byte_length() > 0:
        return grant.username.copy()
    if not grant.user_id.is_nil():
        return format_uuid16_rfc4122(grant.user_id)
    return None


struct IdentitySessionBridge(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Zero-duplication adapter projecting `effect_server_identity` grants, stored sessions,
    and antiforgery bundles directly onto `MerSession`.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass

    @staticmethod
    def from_request(
        req: MerRequest, created_at_secs: Int64 = Int64(0)
    ) -> MerSession:
        """Build a `MerSession` hydrated from `req.identity_grant()` if authenticated.
        """
        var session = MerSession(created_at_secs=created_at_secs, is_new=True)
        var grant_opt = req.identity_grant()
        if case .some(ref grant) = grant_opt:
            Self.apply_scope_grant(session, grant)
        return session^

    @staticmethod
    def apply_scope_grant(mut session: MerSession, grant: ScopeIdentityGrant):
        """Hydrate `session`'s principal binding directly from a Layer-1 `ScopeIdentityGrant`.
        """
        var pid = _grant_principal_id(grant)
        if Bool(pid):
            session._principal_id = pid^
            session._is_new = False
        else:
            session._principal_id = None

    @staticmethod
    def apply_stored_session(
        mut session: MerSession, stored: StoredSessionResult
    ):
        """Hydrate `session`'s principal binding from a persisted `effect_server_identity`
        `StoredSessionResult` without duplicating server-side session storage.
        """
        var uid = stored.actor.user_id()
        if not uid.is_nil():
            session._principal_id = format_uuid16_rfc4122(uid)
        session._is_new = False

    @staticmethod
    def stored_session_revision(stored: StoredSessionResult) -> String:
        """Format the opaque concurrency revision of a `StoredSessionResult` as RFC 4122 text.
        """
        return format_uuid16_rfc4122(stored.revision)

    @staticmethod
    def apply_antiforgery(mut session: MerSession, bundle: AntiforgeryBundle):
        """Populate `session`'s active CSRF token from an `effect_server_identity.AntiforgeryBundle`.
        """
        if not bundle.token.is_empty():
            session.set_csrf_token(bundle.token.copy_to_string())

    @staticmethod
    def apply_antiforgery_to_response(
        mut session: MerSession,
        mut resp: MerResponse,
        bundle: AntiforgeryBundle,
    ):
        """Populate `session`'s CSRF token and attach the Rust-formatted antiforgery `Set-Cookie`
        header from `bundle` onto `resp` without re-parsing or duplicating cookie logic.
        """
        Self.apply_antiforgery(session, bundle)
        if not bundle.set_cookie_header.is_empty():
            resp.headers.append(
                MerHeader(
                    String("set-cookie"),
                    bundle.set_cookie_header.copy_to_string(),
                )
            )

    @staticmethod
    def session_principal_matches_grant(
        session: MerSession, grant: ScopeIdentityGrant
    ) -> Bool:
        """Verify in constant time that `session.principal_id()` matches `grant`'s principal.
        """
        var expected = _grant_principal_id(grant)
        var actual = session.principal_id()
        if case .some(ref exp_id) = expected:
            if case .some(ref act_id) = actual:
                return constant_time_str_eq(act_id, exp_id)
            return False
        return not Bool(actual)

    @staticmethod
    def verify_session_csrf(
        session: MerSession,
        req: MerRequest,
        opts: DefaultCsrfOptions,
        form_token: Optional[String] = None,
    ) -> CsrfCheckOutcome:
        """Verify request CSRF against `session.csrf_token()`, respecting Layer-1
        `effect_server_identity` `csrf_verified` grants when no separate session token is set.
        """
        if not session.has_csrf_token():
            var grant_opt = req.identity_grant()
            if case .some(ref grant) = grant_opt:
                if grant.csrf_verified:
                    return CsrfCheckOutcome.passed(
                        String(
                            "CSRF verified by effect_server_identity"
                            " antiforgery stage"
                        )
                    )
        return verify_csrf_token(req, session.csrf_token(), opts, form_token)


struct IdentitySessionFactory(
    Copyable, Defaultable, ImplicitlyCopyable, MerSessionFactory, Movable
):
    """Pyramid `ISessionFactory` backed by `effect_server_identity` `ScopeIdentityGrant`.

    Register via `Configurator.set_session_factory[IdentitySessionFactory]()`.
    """

    def __init__(out self):
        pass

    @staticmethod
    def load_session(req: MerRequest) -> MerSession:
        return IdentitySessionBridge.from_request(req)

    @staticmethod
    def save_session(
        req: MerRequest, session: MerSession, mut resp: MerResponse
    ):
        _ = req.is_live()
        _ = session.is_new()
        _ = resp.status_code
