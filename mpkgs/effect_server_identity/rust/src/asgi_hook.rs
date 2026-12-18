//! `IdentityAsgiHook` implementing `asgi_server::extension_hooks::AsgiExtensionHook`.
//!
//! Pre-builds ALL authentication, principal-projection, CSRF, authorization, and short-circuit
//! reply templates ONCE at hook construction and composes them directly as lazy `Effect`s
//! executing on `effect_server::host`'s regional `RunFrames` (ZERO per-request stage rebuilding
//! and ZERO detached `eff.run(Arc::new(()))` calls):
//! - `before_environment`: composes untouched `prepared_cookie_stage`, `prepared_bearer_stage`,
//!   and an admitted `NativePrincipalPolicy` projection stage on `RouteKind::Endpoint` (using
//!   non-password admission so password hashing never starves authenticated traffic).
//! - `middleware`: enforces pre-built `ProtectedRouteRule`s via untouched
//!   `selected_antiforgery_stage` and conjunctive `authorization_stage(RoleClaimAuthorizationPolicy)`,
//!   emitting exact `effect_server::reply!`-constructed `401` / `403` HTML-or-plain responses
//!   through `AsgiBridgeError::ShortCircuit`.
//! - `project_scope_extensions`: projects `EXT_IDENTITY_GRANT` into Mojo `AsgiScope` using
//!   regional `GrantTable` (`FixedIndex`, `SlotPool<Buffer>`, `SlotPool<ScopeGrantSlot>`),
//!   guaranteeing zero-copy `Bytes::from_owner` delivery and automatic RAII grant reclamation.

use crate::abi::{
    AUTH_REQ_AUTHENTICATED, AUTH_REQ_CLAIM, AUTH_REQ_CLAIM_TYPE, AUTH_REQ_PERMISSION,
    AUTH_REQ_ROLE, AUTH_REQ_ROUTE_PERMISSION, EXT_IDENTITY_GRANT, IdentityAsgiHookConfig,
    IdentityAuthRequirement, IdentityProtectedRoute, IdentityStatus, MATCH_EXACT, MATCH_PREFIX,
    MATCH_ROUTE_ID, METHOD_ANY, METHOD_DELETE, METHOD_GET, METHOD_HEAD, METHOD_MASK_ALL_KNOWN,
    METHOD_OPTIONS, METHOD_PATCH, METHOD_POST, METHOD_PUT, POL_BEARER, POL_BROWSER_CSRF,
    POL_COOKIES,
};
use crate::grants::GrantEntry;
use crate::service::{
    BridgeDefinition, BridgePolicies, IdentityBackendKind, IdentityBridgeInner,
    IdentityStatusOrError,
};
use asgi_server::extension_hooks::{
    AsgiBridgeEnv, AsgiBridgeError, AsgiExtensionHook, MatchedRouteId, OwnedExtensionEntry,
};
use effect::memory::MemoryError;
use effect::{
    Effect, EffectConstruction, effect, effect_from_result, effect_map_error, effect_sync,
};
use effect_server::native::axum::body::Body;
use effect_server::native::bytes::Bytes;
use effect_server::native::headers;
use effect_server::native::http;
use effect_server::{
    BodyStatus, FiniteReply, HtmlContent, Reply, Request, RouteKind, Server, ServerError, pipeline,
    reply, server,
};
use effect_server_identity::authority::{ProtectedRequestGrant, SelfGrant};
use effect_server_identity::capabilities::NativeBackend;
use effect_server_identity::components::{NativePrincipalPolicy, PrincipalComponents};
use effect_server_identity::native::identity::IdentityResult;
use effect_server_identity::native::identity::axum::{
    AuthorizationRequirement, DEFAULT_PERMISSION_CLAIM_TYPE, RoleClaimAuthorizationPolicy,
    route_permission_value,
};
use effect_server_identity::native::identity::error::{
    DefaultIdentityErrorDescriber, IdentityErrorDescriber,
};
use effect_server_identity::native::identity::models::{IdentityClaim, IdentityUser, UserId};
use effect_server_identity::native::identity::normalization::{
    LookupNormalizer, UpperInvariantLookupNormalizer,
};
use effect_server_identity::native::identity::principal::UserClaimsPrincipalSource;
use effect_server_identity::native::identity::store::{
    BrowserContextStore, QueryableRoleStore, RoleClaimStore, RoleStore, UserClaimStore,
    UserEmailStore, UserLockoutStore, UserRoleStore,
};
use effect_server_identity::policies::PrincipalSelection;
use effect_server_identity::services::{
    AccountSnapshots, ConsentStore, DurableRequests, StoredSessions,
};
use effect_server_identity::{BackendRoleClaimsSource, IdentityError, identity};
use std::ffi::c_void;
use std::num::{NonZeroU16, NonZeroUsize};
use std::sync::Arc;

/// Route matching selector for one `IdentityAsgiHook` protection or anonymous-exemption rule.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum RouteMatchTarget {
    /// Segment-aware path prefix match (`MATCH_PREFIX`).
    Prefix(String),
    /// Exact request path match (`MATCH_EXACT`).
    Exact(String),
    /// Authoritative `MatchedRouteId(u32)` extension match (`MATCH_ROUTE_ID`).
    RouteId(u32),
}

/// One conjunctive requirement compiled onto untouched `identity_rs::axum::RoleClaimAuthorizationPolicy`.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum ParsedAuthRequirement {
    /// `RoleClaimAuthorizationPolicy::require_authenticated_user()`.
    Authenticated,
    /// `RoleClaimAuthorizationPolicy::require_role(...)`.
    Role(String),
    /// `RoleClaimAuthorizationPolicy::require_claim(claim_type, claim_value)`.
    Claim {
        claim_type: String,
        claim_value: String,
    },
    /// `RoleClaimAuthorizationPolicy::require_claim_type(claim_type)`.
    ClaimType(String),
    /// `AuthorizationRequirement::Permission { claim_type, permission }`.
    Permission {
        claim_type: String,
        permission: String,
    },
    /// `RoleClaimAuthorizationPolicy::require_route_permission(method, route)`.
    RoutePermission { method: String, route: String },
}

/// One parsed route protection or explicit anonymous-exemption rule enforced by `IdentityAsgiHook`.
#[derive(Clone, Debug)]
pub struct ParsedProtectedRoute {
    pub match_target: RouteMatchTarget,
    pub method_mask: u16,
    pub allow_anonymous: bool,
    pub required_role: Option<String>,
    pub required_permission: Option<String>,
    pub requirements: Vec<ParsedAuthRequirement>,
    pub require_auth: bool,
    pub require_csrf: bool,
}

impl ParsedProtectedRoute {
    /// Build a segment-aware prefix rule (matching any method) preserving legacy constructor ergonomics.
    #[must_use]
    pub const fn prefix(
        path_prefix: String,
        require_auth: bool,
        require_csrf: bool,
        required_role: Option<String>,
        required_permission: Option<String>,
    ) -> Self {
        Self {
            match_target: RouteMatchTarget::Prefix(path_prefix),
            method_mask: METHOD_ANY,
            allow_anonymous: false,
            required_role,
            required_permission,
            requirements: Vec::new(),
            require_auth,
            require_csrf,
        }
    }
}

/// Parsed configuration for `IdentityAsgiHook`.
#[derive(Clone, Debug)]
pub struct ParsedAsgiHookConfig {
    pub enable_cookie_auth: bool,
    pub enable_bearer_auth: bool,
    pub enforce_global_csrf_on_unsafe: bool,
    pub routes: Vec<ParsedProtectedRoute>,
}

fn slice_to_utf8(m: mojo_effect_bridge::abi::MojoSlice) -> Result<String, IdentityStatus> {
    // SAFETY: caller guarantees slices are readable during registration.
    let b = unsafe { m.as_bytes() }.ok_or(IdentityStatus::Invalid)?;
    core::str::from_utf8(b)
        .map(str::to_owned)
        .map_err(|_| IdentityStatus::Invalid)
}

pub(crate) fn parse_abi_requirement(
    raw: &IdentityAuthRequirement,
) -> Result<ParsedAuthRequirement, IdentityStatus> {
    let primary = slice_to_utf8(raw.primary)?;
    let secondary = slice_to_utf8(raw.secondary)?;
    match raw.kind {
        AUTH_REQ_AUTHENTICATED => {
            if !primary.is_empty() || !secondary.is_empty() {
                return Err(IdentityStatus::Configuration);
            }
            Ok(ParsedAuthRequirement::Authenticated)
        }
        AUTH_REQ_ROLE => {
            if primary.trim().is_empty() || !secondary.is_empty() {
                return Err(IdentityStatus::Configuration);
            }
            Ok(ParsedAuthRequirement::Role(primary))
        }
        AUTH_REQ_CLAIM => {
            if primary.trim().is_empty() || secondary.is_empty() {
                return Err(IdentityStatus::Configuration);
            }
            Ok(ParsedAuthRequirement::Claim {
                claim_type: primary,
                claim_value: secondary,
            })
        }
        AUTH_REQ_CLAIM_TYPE => {
            if primary.trim().is_empty() || !secondary.is_empty() {
                return Err(IdentityStatus::Configuration);
            }
            Ok(ParsedAuthRequirement::ClaimType(primary))
        }
        AUTH_REQ_PERMISSION => {
            if primary.trim().is_empty() {
                return Err(IdentityStatus::Configuration);
            }
            let claim_type = if secondary.is_empty() {
                DEFAULT_PERMISSION_CLAIM_TYPE.to_owned()
            } else if secondary.trim().is_empty() {
                return Err(IdentityStatus::Configuration);
            } else {
                secondary
            };
            Ok(ParsedAuthRequirement::Permission {
                claim_type,
                permission: primary,
            })
        }
        AUTH_REQ_ROUTE_PERMISSION => {
            if primary.trim().is_empty() || secondary.trim().is_empty() {
                return Err(IdentityStatus::Configuration);
            }
            Ok(ParsedAuthRequirement::RoutePermission {
                method: primary,
                route: secondary,
            })
        }
        _ => Err(IdentityStatus::Configuration),
    }
}

impl ParsedAsgiHookConfig {
    /// Parse `IdentityAsgiHookConfig` from C-ABI pointers without silent clamping or defaulting.
    ///
    /// # Errors
    /// Returns `IdentityStatus::Invalid` or `IdentityStatus::Configuration` on null pointers with
    /// non-zero count, invalid UTF-8, unknown method bits/match modes/requirement kinds, invalid
    /// exact paths, or contradictory `allow_anonymous` + authentication/requirement rules.
    pub fn from_abi(raw: &IdentityAsgiHookConfig) -> Result<Self, IdentityStatus> {
        let mut routes = Vec::with_capacity(raw.route_count);
        if raw.route_count > 0 {
            if raw.routes.is_null() {
                return Err(IdentityStatus::Invalid);
            }
            // SAFETY: caller guarantees `raw.routes` points to `raw.route_count` valid entries.
            let slice: &[IdentityProtectedRoute] =
                unsafe { core::slice::from_raw_parts(raw.routes, raw.route_count) };
            for entry in slice {
                if (entry.method_mask & !METHOD_MASK_ALL_KNOWN) != 0 {
                    return Err(IdentityStatus::Configuration);
                }
                let prefix = slice_to_utf8(entry.path_prefix)?;
                let match_target = match entry.match_mode {
                    MATCH_PREFIX => RouteMatchTarget::Prefix(prefix),
                    MATCH_EXACT => {
                        if prefix.is_empty() || !prefix.starts_with('/') {
                            return Err(IdentityStatus::Configuration);
                        }
                        RouteMatchTarget::Exact(prefix)
                    }
                    MATCH_ROUTE_ID => RouteMatchTarget::RouteId(entry.route_id),
                    _ => return Err(IdentityStatus::Configuration),
                };
                let role = slice_to_utf8(entry.required_role)?;
                let perm = slice_to_utf8(entry.required_permission)?;
                let mut requirements = Vec::with_capacity(entry.requirements_len);
                if entry.requirements_len > 0 {
                    if entry.requirements_ptr.is_null() {
                        return Err(IdentityStatus::Invalid);
                    }
                    // SAFETY: caller guarantees `requirements_ptr` holds `requirements_len` entries.
                    let req_slice = unsafe {
                        core::slice::from_raw_parts(entry.requirements_ptr, entry.requirements_len)
                    };
                    for req in req_slice {
                        requirements.push(parse_abi_requirement(req)?);
                    }
                }
                let allow_anonymous = entry.allow_anonymous != 0;
                let require_auth = entry.require_auth != 0;
                let required_role = if role.is_empty() { None } else { Some(role) };
                let required_permission = if perm.is_empty() { None } else { Some(perm) };
                if allow_anonymous
                    && (require_auth
                        || required_role.is_some()
                        || required_permission.is_some()
                        || !requirements.is_empty())
                {
                    return Err(IdentityStatus::Configuration);
                }
                routes.push(ParsedProtectedRoute {
                    match_target,
                    method_mask: entry.method_mask,
                    allow_anonymous,
                    required_role,
                    required_permission,
                    requirements,
                    require_auth,
                    require_csrf: entry.require_csrf != 0,
                });
            }
        }
        Ok(Self {
            enable_cookie_auth: raw.enable_cookie_auth != 0,
            enable_bearer_auth: raw.enable_bearer_auth != 0,
            enforce_global_csrf_on_unsafe: raw.enforce_global_csrf_on_unsafe != 0,
            routes,
        })
    }
}

/// Request-scoped read-only claims metadata stashed by `before_environment` / `middleware`
/// for zero-query projection inside `project_scope_extensions`.
#[derive(Clone, Debug)]
struct ProjectedIdentityClaims {
    user_id: UserId,
    username: String,
    roles: Vec<String>,
    permissions: Vec<String>,
    csrf_verified: bool,
}

const UNAUTHORIZED_HTML: &str = "<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"><title>401 Sign In Required</title></head><body><main><h1>Sign In Required (401)</h1><p>Please sign in to access this page.</p><p><a href=\"/login\">Go to Sign In</a> &middot; <a href=\"/\">Back to Home</a></p></main></body></html>";

const FORBIDDEN_HTML: &str = "<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"><title>403 Access Denied</title></head><body><main><h1>Access Denied (403)</h1><p>Your account does not have the required role or permission for this page.</p><p><a href=\"/login\">Switch Account</a> &middot; <a href=\"/\">Back to Home</a></p></main></body></html>";

fn request_accepts_html(req: &Request) -> bool {
    req.headers()
        .get(http::header::ACCEPT)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|accept| accept.contains("text/html"))
}

/// Exact per-page batch size permitted by upstream `identity_rs::identity::store::QueryableRoleStore`
/// (`crates/effect_server_identity/src/store/schema.rs::NATIVE_COLLECTION_LIMIT = 100`).
/// Used inside a cursor-paginated loop that scans all role pages without truncating at 100 roles.
#[cfg(feature = "sqlx-turso")]
#[allow(clippy::cast_possible_truncation)]
const ROLE_PAGE_BATCH_LIMIT: NonZeroU16 = {
    assert!(effect_server_identity::store::schema::NATIVE_COLLECTION_LIMIT <= u16::MAX as usize);
    assert!(effect_server_identity::store::schema::NATIVE_COLLECTION_LIMIT > 0);
    match NonZeroU16::new(effect_server_identity::store::schema::NATIVE_COLLECTION_LIMIT as u16) {
        Some(limit) => limit,
        None => NonZeroU16::MIN,
    }
};
#[cfg(not(feature = "sqlx-turso"))]
const ROLE_PAGE_BATCH_LIMIT: NonZeroU16 = NonZeroU16::MIN.saturating_add(99);

fn build_finite_plain(status: http::StatusCode, body: &'static [u8]) -> FiniteReply {
    if let Some(limit) = NonZeroUsize::new(body.len())
        && let Ok(body_status) = BodyStatus::new(status)
    {
        let built: Reply<AsgiBridgeError, AsgiBridgeEnv> = reply! {
            status(body_status);
            cache_control(headers::CacheControl::new().with_no_store());
            bytes(
                Bytes::from_static(body),
                http::HeaderValue::from_static("text/plain; charset=utf-8"),
            );
        };
        if let Ok(finite) = built.into_finite(limit) {
            return finite;
        }
    }
    // Preserve exact status and Cache-Control even for body-forbidden dynamic statuses (1xx/204/205/304).
    let mut hdrs = http::HeaderMap::new();
    hdrs.insert(
        http::header::CACHE_CONTROL,
        http::HeaderValue::from_static("no-store"),
    );
    let body_forbidden = status.is_informational()
        || matches!(
            status,
            http::StatusCode::NO_CONTENT
                | http::StatusCode::RESET_CONTENT
                | http::StatusCode::NOT_MODIFIED
        );
    if body_forbidden {
        FiniteReply {
            status,
            headers: hdrs,
            bytes: Bytes::new(),
        }
    } else {
        hdrs.insert(
            http::header::CONTENT_TYPE,
            http::HeaderValue::from_static("text/plain; charset=utf-8"),
        );
        FiniteReply {
            status,
            headers: hdrs,
            bytes: Bytes::from_static(body),
        }
    }
}

fn build_finite_html(status: http::StatusCode, html: &'static str) -> FiniteReply {
    if let Some(limit) = NonZeroUsize::new(html.len())
        && let Ok(body_status) = BodyStatus::new(status)
    {
        let built: Reply<AsgiBridgeError, AsgiBridgeEnv> = reply! {
            status(body_status);
            cache_control(headers::CacheControl::new().with_no_store());
            html(HtmlContent::trusted(html.to_owned()));
        };
        if let Ok(finite) = built.into_finite(limit) {
            return finite;
        }
    }
    build_finite_plain(status, html.as_bytes())
}

fn finite_to_short_circuit(finite: &FiniteReply) -> AsgiBridgeError {
    let mut resp = http::Response::new(if finite.bytes.is_empty() {
        Body::empty()
    } else {
        Body::from(finite.bytes.clone())
    });
    *resp.status_mut() = finite.status;
    *resp.headers_mut() = finite.headers.clone();
    AsgiBridgeError::ShortCircuit(Box::new(resp))
}

/// Pre-built `effect_server::reply!` finite response templates constructed ONCE at hook install.
pub(crate) struct PrebuiltShortCircuits {
    unauthorized_html: FiniteReply,
    unauthorized_plain: FiniteReply,
    forbidden_html: FiniteReply,
    forbidden_plain: FiniteReply,
    csrf_forbidden_plain: FiniteReply,
    service_unavailable: FiniteReply,
    internal_error: FiniteReply,
}

impl PrebuiltShortCircuits {
    pub(crate) fn new() -> Self {
        Self {
            unauthorized_html: build_finite_html(http::StatusCode::UNAUTHORIZED, UNAUTHORIZED_HTML),
            unauthorized_plain: build_finite_plain(http::StatusCode::UNAUTHORIZED, b"Unauthorized"),
            forbidden_html: build_finite_html(http::StatusCode::FORBIDDEN, FORBIDDEN_HTML),
            forbidden_plain: build_finite_plain(http::StatusCode::FORBIDDEN, b"Forbidden"),
            csrf_forbidden_plain: build_finite_plain(
                http::StatusCode::FORBIDDEN,
                b"CSRF Forbidden",
            ),
            service_unavailable: build_finite_plain(
                http::StatusCode::SERVICE_UNAVAILABLE,
                b"Service Unavailable",
            ),
            internal_error: build_finite_plain(
                http::StatusCode::INTERNAL_SERVER_ERROR,
                b"Internal Server Error",
            ),
        }
    }

    pub(crate) fn unauthorized(&self, accepts_html: bool) -> AsgiBridgeError {
        finite_to_short_circuit(if accepts_html {
            &self.unauthorized_html
        } else {
            &self.unauthorized_plain
        })
    }

    pub(crate) fn forbidden(&self, accepts_html: bool) -> AsgiBridgeError {
        finite_to_short_circuit(if accepts_html {
            &self.forbidden_html
        } else {
            &self.forbidden_plain
        })
    }

    fn csrf_forbidden(&self, accepts_html: bool) -> AsgiBridgeError {
        finite_to_short_circuit(if accepts_html {
            &self.forbidden_html
        } else {
            &self.csrf_forbidden_plain
        })
    }

    fn map_inner_identity_error(&self, accepts_html: bool, err: &IdentityError) -> AsgiBridgeError {
        match err {
            IdentityError::Unauthorized | IdentityError::StaleGrant => {
                self.unauthorized(accepts_html)
            }
            IdentityError::Policy(status) => {
                if *status == http::StatusCode::UNAUTHORIZED {
                    self.unauthorized(accepts_html)
                } else if *status == http::StatusCode::FORBIDDEN {
                    self.forbidden(accepts_html)
                } else {
                    finite_to_short_circuit(&build_finite_plain(*status, b"Policy Rejected"))
                }
            }
            IdentityError::Admission(_) => finite_to_short_circuit(&self.service_unavailable),
            IdentityError::Configuration(_)
            | IdentityError::MissingCapability(_)
            | IdentityError::MissingPolicy(_)
            | IdentityError::WrongConfiguration
            | IdentityError::Native(_)
            | IdentityError::Input(_)
            | IdentityError::Bearer(_)
            | IdentityError::Ticket(_)
            | IdentityError::Token(_) => self.forbidden(accepts_html),
            #[cfg(feature = "sqlx-turso")]
            IdentityError::Record(_) => self.forbidden(accepts_html),
            IdentityError::Store(_) => finite_to_short_circuit(&self.internal_error),
            #[cfg(feature = "sqlx-turso")]
            IdentityError::Sql(_) => finite_to_short_circuit(&self.internal_error),
        }
    }

    pub(crate) fn map_identity_error(
        &self,
        accepts_html: bool,
        err: &IdentityStatusOrError,
    ) -> AsgiBridgeError {
        match err {
            IdentityStatusOrError::Identity(inner) => {
                self.map_inner_identity_error(accepts_html, inner)
            }
            IdentityStatusOrError::Status(status, code) => match status {
                IdentityStatus::Unauthorized | IdentityStatus::StaleGrant => {
                    self.unauthorized(accepts_html)
                }
                IdentityStatus::PolicyRejected => {
                    if *code == http::StatusCode::UNAUTHORIZED.as_u16() {
                        self.unauthorized(accepts_html)
                    } else if *code == http::StatusCode::FORBIDDEN.as_u16() {
                        self.forbidden(accepts_html)
                    } else {
                        let http_code = http::StatusCode::from_u16(*code)
                            .unwrap_or(http::StatusCode::FORBIDDEN);
                        finite_to_short_circuit(&build_finite_plain(http_code, b"Policy Rejected"))
                    }
                }
                IdentityStatus::AdmissionFull
                | IdentityStatus::AdmissionClosed
                | IdentityStatus::MemoryNoSlot
                | IdentityStatus::MemoryTooLarge
                | IdentityStatus::MemoryBudget
                | IdentityStatus::MemoryClosed
                | IdentityStatus::MemoryBusy => finite_to_short_circuit(&self.service_unavailable),
                IdentityStatus::StoreFailed
                | IdentityStatus::SqlFailed
                | IdentityStatus::Defect => finite_to_short_circuit(&self.internal_error),
                IdentityStatus::Ok
                | IdentityStatus::Pending
                | IdentityStatus::Invalid
                | IdentityStatus::Configuration
                | IdentityStatus::MissingCapability
                | IdentityStatus::MissingPolicy
                | IdentityStatus::WrongConfiguration
                | IdentityStatus::NativeRejected
                | IdentityStatus::RecordFailed
                | IdentityStatus::RecordBound
                | IdentityStatus::RecordConflict
                | IdentityStatus::InputFailed
                | IdentityStatus::BearerFailed
                | IdentityStatus::TicketFailed
                | IdentityStatus::TokenFailed
                | IdentityStatus::UnsupportedFeature
                | IdentityStatus::Cancelled => self.forbidden(accepts_html),
            },
        }
    }
}

const fn method_bit(method: &http::Method) -> u16 {
    match *method {
        http::Method::GET => METHOD_GET,
        http::Method::HEAD => METHOD_HEAD,
        http::Method::POST => METHOD_POST,
        http::Method::PUT => METHOD_PUT,
        http::Method::PATCH => METHOD_PATCH,
        http::Method::DELETE => METHOD_DELETE,
        http::Method::OPTIONS => METHOD_OPTIONS,
        _ => 0,
    }
}

const fn method_matches_mask(method: &http::Method, method_mask: u16) -> bool {
    method_mask == METHOD_ANY || (method_mask & method_bit(method)) != 0
}

fn path_matches_prefix(path: &str, prefix: &str) -> bool {
    if prefix.is_empty() || prefix == "/" {
        return true;
    }
    if path == prefix {
        return true;
    }
    if prefix.ends_with('/') {
        return path.starts_with(prefix);
    }
    path.strip_prefix(prefix)
        .is_some_and(|rest| rest.is_empty() || rest.starts_with('/'))
}

/// Deterministic specificity ordering: `RouteId` > `Exact` > longest `Prefix`;
/// within equal `(tier, prefix_len)`, method-restricted rules outrank wildcard-method rules.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Ord, PartialOrd)]
struct RulePrecedence {
    tier: u8,
    prefix_len: usize,
    method_specific: u8,
}

impl RulePrecedence {
    const fn for_rule(target: &RouteMatchTarget, method_mask: u16) -> Self {
        let method_specific = if method_mask == METHOD_ANY { 0 } else { 1 };
        match target {
            RouteMatchTarget::Prefix(prefix) => Self {
                tier: 0,
                prefix_len: prefix.len(),
                method_specific,
            },
            RouteMatchTarget::Exact(_) => Self {
                tier: 1,
                prefix_len: 0,
                method_specific,
            },
            RouteMatchTarget::RouteId(_) => Self {
                tier: 2,
                prefix_len: 0,
                method_specific,
            },
        }
    }
}

const fn is_unsafe_method(method: &http::Method) -> bool {
    !matches!(
        *method,
        http::Method::GET | http::Method::HEAD | http::Method::OPTIONS
    )
}

/// Thin native `UserClaimsPrincipalSource` adapter over an admitted invocation's scoped backend.
struct BackendPrincipalSource<'a, B>(&'a B);

impl<B> UserClaimsPrincipalSource<IdentityUser> for BackendPrincipalSource<'_, B>
where
    B: NativeBackend + UserClaimStore + UserRoleStore,
{
    fn get_user_id(
        &self,
        user: &IdentityUser,
    ) -> impl std::future::Future<Output = Result<String, IdentityResult>> + Send {
        std::future::ready(Ok(user.id().to_string()))
    }

    fn get_user_name(
        &self,
        user: &IdentityUser,
    ) -> impl std::future::Future<Output = Result<Option<String>, IdentityResult>> + Send {
        std::future::ready(Ok(user.user_name().map(|u| u.as_str().to_owned())))
    }

    fn get_email(
        &self,
        user: &IdentityUser,
    ) -> impl std::future::Future<Output = Result<Option<String>, IdentityResult>> + Send {
        std::future::ready(Ok(user.email().map(|e| e.as_str().to_owned())))
    }

    fn get_security_stamp(
        &self,
        user: &IdentityUser,
    ) -> impl std::future::Future<Output = Result<Option<String>, IdentityResult>> + Send {
        std::future::ready(Ok(Some(user.security_stamp().as_str().to_owned())))
    }

    async fn get_claims(&self, user: &IdentityUser) -> Result<Vec<IdentityClaim>, IdentityResult> {
        self.0.get_user_claims(&user.id()).await.map_err(|_| {
            IdentityResult::failed(vec![DefaultIdentityErrorDescriber.default_error()])
        })
    }

    async fn get_roles(&self, user: &IdentityUser) -> Result<Vec<String>, IdentityResult> {
        self.0
            .get_user_roles(&user.id())
            .await
            .map(|roles| roles.into_iter().map(|n| n.as_str().to_owned()).collect())
            .map_err(|_| {
                IdentityResult::failed(vec![DefaultIdentityErrorDescriber.default_error()])
            })
    }
}

/// Map a regional `MemoryError` from `EffectConstruction` into `AsgiBridgeError`.
pub(crate) const fn asgi_memory_error(mem: MemoryError) -> AsgiBridgeError {
    AsgiBridgeError::Server(ServerError::Memory(mem))
}

type BoolStage =
    Arc<dyn Fn(Request) -> Effect<bool, IdentityStatusOrError, AsgiBridgeEnv> + Send + Sync>;
type UnitStage =
    Arc<dyn Fn(Request) -> Effect<(), IdentityStatusOrError, AsgiBridgeEnv> + Send + Sync>;
pub(crate) type AuthzPolicyStage = Arc<
    dyn Fn(
            Request,
            RoleClaimAuthorizationPolicy,
        ) -> Effect<(), IdentityStatusOrError, AsgiBridgeEnv>
        + Send
        + Sync,
>;

struct PrebuiltProtectedRoute {
    match_target: RouteMatchTarget,
    method_mask: u16,
    precedence: RulePrecedence,
    allow_anonymous: bool,
    require_auth: bool,
    require_csrf: bool,
    policy_requirements: Vec<AuthorizationRequirement>,
}

impl PrebuiltProtectedRoute {
    fn matches(&self, method: &http::Method, path: &str, matched_route_id: Option<u32>) -> bool {
        if !method_matches_mask(method, self.method_mask) {
            return false;
        }
        match &self.match_target {
            RouteMatchTarget::Prefix(prefix) => path_matches_prefix(path, prefix),
            RouteMatchTarget::Exact(exact) => path == exact,
            RouteMatchTarget::RouteId(id) => matched_route_id == Some(*id),
        }
    }
}

struct PrebuiltStages {
    cookie_stage: Option<BoolStage>,
    bearer_stage: Option<BoolStage>,
    principal_stage: UnitStage,
    antiforgery_stage: Option<BoolStage>,
    authz_stage: AuthzPolicyStage,
    routes: Vec<PrebuiltProtectedRoute>,
}

fn normalize_role_name(role: &str) -> Result<String, IdentityStatus> {
    let trimmed = role.trim();
    if trimmed.is_empty() {
        return Err(IdentityStatus::Configuration);
    }
    UpperInvariantLookupNormalizer::new()
        .normalize_name(Some(trimmed))
        .ok_or(IdentityStatus::Configuration)
}

fn compile_route_requirements(
    route: &ParsedProtectedRoute,
) -> Result<Vec<AuthorizationRequirement>, IdentityStatus> {
    if (route.method_mask & !METHOD_MASK_ALL_KNOWN) != 0 {
        return Err(IdentityStatus::Configuration);
    }
    if let RouteMatchTarget::Exact(exact) = &route.match_target
        && (exact.is_empty() || !exact.starts_with('/'))
    {
        return Err(IdentityStatus::Configuration);
    }
    if route.allow_anonymous {
        if route.require_auth
            || route.required_role.is_some()
            || route.required_permission.is_some()
            || !route.requirements.is_empty()
        {
            return Err(IdentityStatus::Configuration);
        }
        return Ok(Vec::new());
    }

    let mut compiled = Vec::with_capacity(
        usize::from(route.required_role.is_some())
            + usize::from(route.required_permission.is_some())
            + route.requirements.len(),
    );
    if let Some(role) = &route.required_role {
        compiled.push(AuthorizationRequirement::Role(normalize_role_name(role)?));
    }
    if let Some(perm) = &route.required_permission {
        if perm.trim().is_empty() {
            return Err(IdentityStatus::Configuration);
        }
        compiled.push(AuthorizationRequirement::Permission {
            claim_type: DEFAULT_PERMISSION_CLAIM_TYPE.to_owned(),
            permission: perm.clone(),
        });
    }
    for req in &route.requirements {
        match req {
            ParsedAuthRequirement::Authenticated => {
                compiled.push(AuthorizationRequirement::Authenticated);
            }
            ParsedAuthRequirement::Role(role) => {
                compiled.push(AuthorizationRequirement::Role(normalize_role_name(role)?));
            }
            ParsedAuthRequirement::Claim {
                claim_type,
                claim_value,
            } => {
                if claim_type.trim().is_empty() || claim_value.is_empty() {
                    return Err(IdentityStatus::Configuration);
                }
                compiled.push(AuthorizationRequirement::Claim {
                    claim_type: claim_type.clone(),
                    claim_value: claim_value.clone(),
                });
            }
            ParsedAuthRequirement::ClaimType(claim_type) => {
                if claim_type.trim().is_empty() {
                    return Err(IdentityStatus::Configuration);
                }
                compiled.push(AuthorizationRequirement::ClaimType(claim_type.clone()));
            }
            ParsedAuthRequirement::Permission {
                claim_type,
                permission,
            } => {
                if permission.trim().is_empty() || claim_type.trim().is_empty() {
                    return Err(IdentityStatus::Configuration);
                }
                compiled.push(AuthorizationRequirement::Permission {
                    claim_type: claim_type.clone(),
                    permission: permission.clone(),
                });
            }
            ParsedAuthRequirement::RoutePermission { method, route } => {
                if method.trim().is_empty() || route.trim().is_empty() {
                    return Err(IdentityStatus::Configuration);
                }
                compiled.push(AuthorizationRequirement::Permission {
                    claim_type: DEFAULT_PERMISSION_CLAIM_TYPE.to_owned(),
                    permission: route_permission_value(method, route),
                });
            }
        }
    }
    Ok(compiled)
}

/// Compile one `ParsedAuthRequirement` into a validated `AuthorizationRequirement`.
pub(crate) fn compile_parsed_requirement(
    req: &ParsedAuthRequirement,
) -> Result<AuthorizationRequirement, IdentityStatus> {
    match req {
        ParsedAuthRequirement::Authenticated => Ok(AuthorizationRequirement::Authenticated),
        ParsedAuthRequirement::Role(role) => {
            Ok(AuthorizationRequirement::Role(normalize_role_name(role)?))
        }
        ParsedAuthRequirement::Claim {
            claim_type,
            claim_value,
        } => {
            if claim_type.trim().is_empty() || claim_value.is_empty() {
                return Err(IdentityStatus::Configuration);
            }
            Ok(AuthorizationRequirement::Claim {
                claim_type: claim_type.clone(),
                claim_value: claim_value.clone(),
            })
        }
        ParsedAuthRequirement::ClaimType(claim_type) => {
            if claim_type.trim().is_empty() {
                return Err(IdentityStatus::Configuration);
            }
            Ok(AuthorizationRequirement::ClaimType(claim_type.clone()))
        }
        ParsedAuthRequirement::Permission {
            claim_type,
            permission,
        } => {
            if permission.trim().is_empty() || claim_type.trim().is_empty() {
                return Err(IdentityStatus::Configuration);
            }
            Ok(AuthorizationRequirement::Permission {
                claim_type: claim_type.clone(),
                permission: permission.clone(),
            })
        }
        ParsedAuthRequirement::RoutePermission { method, route } => {
            if method.trim().is_empty() || route.trim().is_empty() {
                return Err(IdentityStatus::Configuration);
            }
            Ok(AuthorizationRequirement::Permission {
                claim_type: DEFAULT_PERMISSION_CLAIM_TYPE.to_owned(),
                permission: route_permission_value(method, route),
            })
        }
    }
}

/// Compile a non-empty slice of `ParsedAuthRequirement` into one conjunctive `RoleClaimAuthorizationPolicy`.
pub(crate) fn compile_policy_from_requirements(
    reqs: &[ParsedAuthRequirement],
) -> Result<RoleClaimAuthorizationPolicy, IdentityStatus> {
    if reqs.is_empty() {
        return Err(IdentityStatus::Configuration);
    }
    let mut policy = RoleClaimAuthorizationPolicy::require_authenticated_user();
    for req in reqs {
        let compiled = compile_parsed_requirement(req)?;
        if compiled != AuthorizationRequirement::Authenticated {
            policy = policy.with_requirement(compiled);
        }
    }
    Ok(policy)
}

/// Merge all active protective rules' requirements into ONE conjunctive untouched
/// `RoleClaimAuthorizationPolicy`, executing at most one `authorization_stage` per request.
fn merge_route_policy(
    requirement_sets: &[&[AuthorizationRequirement]],
) -> Option<RoleClaimAuthorizationPolicy> {
    let total: usize = requirement_sets.iter().map(|s| s.len()).sum();
    if total == 0 {
        return None;
    }
    let mut policy = RoleClaimAuthorizationPolicy::require_authenticated_user();
    for reqs in requirement_sets {
        for req in *reqs {
            if *req != AuthorizationRequirement::Authenticated {
                policy = policy.with_requirement(req.clone());
            }
        }
    }
    Some(policy)
}

async fn resolve_role_display_names<B: QueryableRoleStore>(
    backend: &B,
    roles: &mut [String],
) -> Result<(), IdentityError> {
    if roles.is_empty() {
        return Ok(());
    }
    let mut resolved = vec![false; roles.len()];
    let mut remaining = roles.len();
    let mut after = None;
    while remaining > 0 {
        let page = backend
            .list_roles_page(after, ROLE_PAGE_BATCH_LIMIT)
            .await
            .map_err(IdentityError::Store)?;
        for (norm, done) in roles.iter_mut().zip(resolved.iter_mut()) {
            if *done {
                continue;
            }
            if let Some(found) = page.roles().iter().find(|r| {
                r.normalized_name()
                    .is_some_and(|n| n.as_str() == norm.as_str())
            }) {
                if let Some(display) = found.name() {
                    *norm = display.as_str().to_owned();
                }
                *done = true;
                remaining = remaining.saturating_sub(1);
            }
        }
        let Some(next) = page.next() else {
            break;
        };
        if after.is_some_and(|prev| next <= prev) {
            break;
        }
        after = Some(next);
    }
    Ok(())
}

/// Named principal-claims projection body shared between `IdentityAsgiHook` and upfront demand.
///
/// # Errors
/// Propagates actor revalidation, principal creation, or role-display lookup errors.
pub(crate) async fn run_principal_projection<B>(
    (request, actor): (Request, SelfGrant),
    authority: effect_server_identity::authority::IdentityAuthority<B>,
    policies: Arc<BridgePolicies>,
) -> Result<(), IdentityError>
where
    B: NativeBackend
        + BrowserContextStore
        + UserEmailStore
        + UserLockoutStore
        + UserClaimStore
        + UserRoleStore
        + RoleStore
        + RoleClaimStore
        + QueryableRoleStore,
{
    let user = authority.revalidate(&actor).await?;
    let principal_policy = policies.principal_policy()?;
    let source = BackendPrincipalSource(authority.backend());
    let role_source = BackendRoleClaimsSource::new(authority.backend());
    let principal = principal_policy
        .create_with_roles(&source, &role_source, &user)
        .await
        .map_err(IdentityError::Native)?;
    let opts =
        <NativePrincipalPolicy as PrincipalComponents<BackendPrincipalSource<'_, B>>>::claims_options(
            principal_policy,
        );
    let username = principal
        .find_first_value(&opts.user_name_claim_type)
        .map_or_default(str::to_owned);
    let mut roles: Vec<String> = principal
        .find_values(&opts.role_claim_type)
        .map(str::to_owned)
        .collect();
    let permissions: Vec<String> = principal
        .find_values(DEFAULT_PERMISSION_CLAIM_TYPE)
        .map(str::to_owned)
        .collect();
    resolve_role_display_names(authority.backend(), &mut roles).await?;
    request.insert_extension(ProjectedIdentityClaims {
        user_id: actor.user_id(),
        username,
        roles,
        permissions,
        csrf_verified: false,
    });
    Ok(())
}

fn build_principal_projection_stage<B, Ac, Se, Ke, Co, De, No, Jo>(
    definition: &BridgeDefinition<B, Ac, Se, Ke, Co, De, No, Jo>,
    storage: &EffectConstruction<AsgiBridgeEnv, IdentityStatusOrError>,
) -> Result<UnitStage, IdentityStatus>
where
    B: NativeBackend
        + BrowserContextStore
        + UserEmailStore
        + UserLockoutStore
        + UserClaimStore
        + UserRoleStore
        + RoleStore
        + RoleClaimStore
        + QueryableRoleStore,
    Ac: AccountSnapshots + 'static,
    Se: StoredSessions + 'static,
    Ke: Send + Sync + 'static,
    Co: ConsentStore<Document = Vec<u8>> + 'static,
    De: DurableRequests<Request = Vec<u8>> + 'static,
    No: DurableRequests<Request = Vec<u8>> + 'static,
    Jo: DurableRequests<Request = Vec<u8>> + 'static,
{
    let def_proj = definition
        .try_clone()
        .map_err(IdentityStatus::from_memory)?;
    let stage_storage = storage.try_clone().map_err(IdentityStatus::from_memory)?;
    Ok(Arc::new(move |request: Request| {
        let Some(actor) = request.with_extensions(|ext| ext.get::<SelfGrant>().cloned()) else {
            return effect_sync! { storage: &stage_storage, body: || (), };
        };
        identity! {
            identity: &def_proj,
            storage: &stage_storage,
            authorize_once((request, actor)),
            authorize: run_principal_projection::<B>,
        }
    }))
}

/// Build a reusable lazy `authorization_stage` dispatcher without pinning permanent
/// recipe frames in `definition.recipes()` at hook installation time.
pub(crate) fn build_policy_authz_stage<B, Ac, Se, Ke, Co, De, No, Jo>(
    definition: &BridgeDefinition<B, Ac, Se, Ke, Co, De, No, Jo>,
    storage: &EffectConstruction<AsgiBridgeEnv, IdentityStatusOrError>,
) -> Result<AuthzPolicyStage, IdentityStatus>
where
    B: NativeBackend
        + BrowserContextStore
        + UserEmailStore
        + UserLockoutStore
        + UserClaimStore
        + UserRoleStore
        + QueryableRoleStore,
    Ac: AccountSnapshots + 'static,
    Se: StoredSessions + 'static,
    Ke: Send + Sync + 'static,
    Co: ConsentStore<Document = Vec<u8>> + 'static,
    De: DurableRequests<Request = Vec<u8>> + 'static,
    No: DurableRequests<Request = Vec<u8>> + 'static,
    Jo: DurableRequests<Request = Vec<u8>> + 'static,
{
    let def_route = definition
        .try_clone()
        .map_err(IdentityStatus::from_memory)?;
    let route_storage = storage.try_clone().map_err(IdentityStatus::from_memory)?;
    Ok(Arc::new(
        move |request: Request, policy: RoleClaimAuthorizationPolicy| {
            let stage = identity! {
                identity: &def_route,
                storage: &route_storage,
                authorization_stage(policy),
            };
            stage(request)
        },
    ))
}

/// Build a reusable `AuthzPolicyStage` directly from `IdentityBridgeInner` (shared with D19 endpoints).
///
/// # Errors
/// Returns `IdentityStatus` if retaining regional construction storage fails.
pub(crate) fn build_authz_stage_for_inner(
    inner: &IdentityBridgeInner,
) -> Result<AuthzPolicyStage, IdentityStatus> {
    match &inner.backend {
        IdentityBackendKind::Memory(stack) => {
            let id_storage = stack
                .definition
                .construction(IdentityStatusOrError::from_memory)
                .map_err(IdentityStatus::from_memory)?;
            build_policy_authz_stage(&stack.definition, &id_storage)
        }
        #[cfg(feature = "sqlx-turso")]
        IdentityBackendKind::Sqlx(stack) => {
            let id_storage = stack
                .definition
                .construction(IdentityStatusOrError::from_memory)
                .map_err(IdentityStatus::from_memory)?;
            build_policy_authz_stage(&stack.definition, &id_storage)
        }
    }
}

fn build_stages_for_definition<B, Ac, Se, Ke, Co, De, No, Jo>(
    definition: &BridgeDefinition<B, Ac, Se, Ke, Co, De, No, Jo>,
    config: &ParsedAsgiHookConfig,
    enabled_policies: u32,
    cookie_limit: NonZeroUsize,
    bearer_limit: NonZeroUsize,
) -> Result<PrebuiltStages, IdentityStatus>
where
    B: NativeBackend
        + BrowserContextStore
        + UserEmailStore
        + UserLockoutStore
        + UserClaimStore
        + UserRoleStore
        + RoleStore
        + RoleClaimStore
        + QueryableRoleStore,
    Ac: AccountSnapshots + 'static,
    Se: StoredSessions + 'static,
    Ke: Send + Sync + 'static,
    Co: ConsentStore<Document = Vec<u8>> + 'static,
    De: DurableRequests<Request = Vec<u8>> + 'static,
    No: DurableRequests<Request = Vec<u8>> + 'static,
    Jo: DurableRequests<Request = Vec<u8>> + 'static,
{
    let id_storage = definition
        .construction(IdentityStatusOrError::from_memory)
        .map_err(IdentityStatus::from_memory)?;

    let cookie_stage: Option<BoolStage> =
        if config.enable_cookie_auth && (enabled_policies & POL_COOKIES) != 0 {
            let stage = identity! {
                identity: definition,
                storage: &id_storage,
                prepared_cookie_stage(cookie_limit),
            };
            Some(Arc::new(stage))
        } else {
            None
        };

    let bearer_stage: Option<BoolStage> =
        if config.enable_bearer_auth && (enabled_policies & POL_BEARER) != 0 {
            let stage = identity! {
                identity: definition,
                storage: &id_storage,
                prepared_bearer_stage(bearer_limit),
            };
            Some(Arc::new(stage))
        } else {
            None
        };

    let principal_stage = build_principal_projection_stage(definition, &id_storage)?;

    let antiforgery_stage: Option<BoolStage> = if (enabled_policies & POL_BROWSER_CSRF) != 0 {
        let stage = identity! {
            identity: definition,
            storage: &id_storage,
            selected_antiforgery_stage(),
        };
        Some(Arc::new(stage))
    } else {
        None
    };

    let authz_stage = build_policy_authz_stage(definition, &id_storage)?;

    let mut routes = Vec::with_capacity(config.routes.len());
    for route in &config.routes {
        let policy_requirements = compile_route_requirements(route)?;
        let precedence = RulePrecedence::for_rule(&route.match_target, route.method_mask);
        routes.push(PrebuiltProtectedRoute {
            match_target: route.match_target.clone(),
            method_mask: route.method_mask,
            precedence,
            allow_anonymous: route.allow_anonymous,
            require_auth: !route.allow_anonymous
                && (route.require_auth || !policy_requirements.is_empty()),
            require_csrf: route.require_csrf,
            policy_requirements,
        });
    }

    Ok(PrebuiltStages {
        cookie_stage,
        bearer_stage,
        principal_stage,
        antiforgery_stage,
        authz_stage,
        routes,
    })
}

/// ASGI extension hook integrating untouched `crates/effect_server_identity` stages into
/// `mpkgs/asgi`'s `Server<AsgiBridgeError, AsgiBridgeEnv>`.
pub struct IdentityAsgiHook {
    stages: Arc<PrebuiltStages>,
    short_circuits: Arc<PrebuiltShortCircuits>,
    asgi_storage: EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
    enforce_global_csrf_on_unsafe: bool,
    /// Declared LAST so `stages` and `asgi_storage` release their regional handles
    /// before the last `Arc<IdentityBridgeInner>` drops `PreparedMemory`.
    inner: Arc<IdentityBridgeInner>,
}

impl IdentityAsgiHook {
    /// Construct an `IdentityAsgiHook`, pre-building auth, principal, CSRF, route authorization,
    /// and short-circuit reply templates ONCE up front over `definition.recipes()`.
    ///
    /// # Errors
    /// Returns `IdentityStatus` if retaining regional recipe construction storage fails.
    pub fn new(
        inner: Arc<IdentityBridgeInner>,
        config: &ParsedAsgiHookConfig,
    ) -> Result<Self, IdentityStatus> {
        let cookie_limit = inner.config.cookie_header_limit_bytes;
        let bearer_limit = inner.config.bearer_header_limit_bytes;
        let enabled = inner.config.enabled_policies;

        let (stages, asgi_storage) = match &inner.backend {
            IdentityBackendKind::Memory(stack) => (
                build_stages_for_definition(
                    &stack.definition,
                    config,
                    enabled,
                    cookie_limit,
                    bearer_limit,
                )?,
                stack
                    .definition
                    .construction(asgi_memory_error)
                    .map_err(IdentityStatus::from_memory)?,
            ),
            #[cfg(feature = "sqlx-turso")]
            IdentityBackendKind::Sqlx(stack) => (
                build_stages_for_definition(
                    &stack.definition,
                    config,
                    enabled,
                    cookie_limit,
                    bearer_limit,
                )?,
                stack
                    .definition
                    .construction(asgi_memory_error)
                    .map_err(IdentityStatus::from_memory)?,
            ),
        };

        Ok(Self {
            inner,
            stages: Arc::new(stages),
            short_circuits: Arc::new(PrebuiltShortCircuits::new()),
            asgi_storage,
            enforce_global_csrf_on_unsafe: config.enforce_global_csrf_on_unsafe,
        })
    }

    /// Map a stage `Effect` error into `AsgiBridgeError`.
    ///
    /// Uses ordinary `effect_map_error!` because `IdentityDefinition` uses
    /// `Effect::from_exit_future_with_context_with_storage` (`cleanup_bound: None`), for which
    /// `Effect::map_error_with_storage` returns `MemoryError::UnsupportedRunContract`.
    fn map_stage_error<A: Send + 'static>(
        sc: Arc<PrebuiltShortCircuits>,
        accepts_html: bool,
        stage_eff: Effect<A, IdentityStatusOrError, AsgiBridgeEnv>,
    ) -> Effect<A, AsgiBridgeError, AsgiBridgeEnv> {
        effect_map_error! {
            program: stage_eff,
            map |err| { sc.map_identity_error(accepts_html, &err) },
        }
    }

    fn chain_bearer_stage(
        &self,
        auth_eff: Effect<bool, AsgiBridgeError, AsgiBridgeEnv>,
        request: &Request,
        bearer_stage: &BoolStage,
        accepts_html: bool,
    ) -> Effect<bool, AsgiBridgeError, AsgiBridgeEnv> {
        let req_bearer = match request.try_clone() {
            Ok(r) => r,
            Err(mem) => return Effect::construction_refused(&self.asgi_storage, mem),
        };
        let step_storage = match self.asgi_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return Effect::construction_refused(&self.asgi_storage, mem),
        };
        let bearer_stage = Arc::clone(bearer_stage);
        let sc = Arc::clone(&self.short_circuits);
        effect! {
            bind;
            storage: &self.asgi_storage,
            program: auth_eff,
            body: move |authenticated| {
                if authenticated {
                    return effect_sync! { storage: &step_storage, body: || true, };
                }
                match req_bearer.try_clone() {
                    Ok(r) => Self::map_stage_error(Arc::clone(&sc), accepts_html, bearer_stage(r)),
                    Err(mem) => Effect::construction_refused(&step_storage, mem),
                }
            },
        }
    }

    fn run_auth_stages(&self, request: Request) -> Effect<(), AsgiBridgeError, AsgiBridgeEnv> {
        // Run authentication stages strictly on `RouteKind::Endpoint`.
        if request.with_extensions(|ext| ext.get::<RouteKind>().copied()) == Some(RouteKind::Native)
        {
            return effect_sync! { storage: &self.asgi_storage, body: || (), };
        }
        if self.stages.cookie_stage.is_none() && self.stages.bearer_stage.is_none() {
            return effect_sync! { storage: &self.asgi_storage, body: || (), };
        }

        let accepts_html = request_accepts_html(&request);
        let mut auth_eff: Effect<bool, AsgiBridgeError, AsgiBridgeEnv> =
            if let Some(cookie_stage) = &self.stages.cookie_stage {
                let req_cookie = match request.try_clone() {
                    Ok(r) => r,
                    Err(mem) => return Effect::construction_refused(&self.asgi_storage, mem),
                };
                Self::map_stage_error(
                    Arc::clone(&self.short_circuits),
                    accepts_html,
                    cookie_stage(req_cookie),
                )
            } else {
                effect_sync! { storage: &self.asgi_storage, body: || false, }
            };

        if let Some(bearer_stage) = &self.stages.bearer_stage {
            auth_eff = self.chain_bearer_stage(auth_eff, &request, bearer_stage, accepts_html);
        }

        let step_storage = match self.asgi_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return Effect::construction_refused(&self.asgi_storage, mem),
        };
        let principal_stage = Arc::clone(&self.stages.principal_stage);
        let sc = Arc::clone(&self.short_circuits);
        effect! {
            bind;
            storage: &self.asgi_storage,
            program: auth_eff,
            body: move |authenticated| {
                if !authenticated {
                    return effect_sync! { storage: &step_storage, body: || (), };
                }
                match request.try_clone() {
                    Ok(r) => {
                        Self::map_stage_error(Arc::clone(&sc), accepts_html, principal_stage(r))
                    }
                    Err(mem) => Effect::construction_refused(&step_storage, mem),
                }
            },
        }
    }

    fn build_csrf_check_effect(
        &self,
        request: &Request,
        csrf_stage: &BoolStage,
        accepts_html: bool,
    ) -> Effect<(), AsgiBridgeError, AsgiBridgeEnv> {
        let req_csrf = match request.try_clone() {
            Ok(r) => r,
            Err(mem) => return Effect::construction_refused(&self.asgi_storage, mem),
        };
        let req_after_csrf = match request.try_clone() {
            Ok(r) => r,
            Err(mem) => return Effect::construction_refused(&self.asgi_storage, mem),
        };
        let step_storage = match self.asgi_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return Effect::construction_refused(&self.asgi_storage, mem),
        };
        let sc_fail = Arc::clone(&self.short_circuits);
        let csrf_eff = Self::map_stage_error(
            Arc::clone(&self.short_circuits),
            accepts_html,
            csrf_stage(req_csrf),
        );
        effect! {
            bind;
            storage: &self.asgi_storage,
            program: csrf_eff,
            body: move |verified| {
                if verified {
                    if let Some(mut claims) = req_after_csrf
                        .with_extensions(|ext| ext.get::<ProjectedIdentityClaims>().cloned())
                    {
                        claims.csrf_verified = true;
                        req_after_csrf.insert_extension(claims);
                    }
                    effect_sync! { storage: &step_storage, body: || (), }
                } else {
                    effect_from_result! {
                        once;
                        storage: &step_storage,
                        result: Err(sc_fail.csrf_forbidden(accepts_html)),
                    }
                }
            },
        }
    }

    fn chain_authz_policy(
        &self,
        prev: Option<Effect<(), AsgiBridgeError, AsgiBridgeEnv>>,
        request: &Request,
        policy: RoleClaimAuthorizationPolicy,
        accepts_html: bool,
    ) -> Effect<(), AsgiBridgeError, AsgiBridgeEnv> {
        let req_authz = match request.try_clone() {
            Ok(r) => r,
            Err(mem) => return Effect::construction_refused(&self.asgi_storage, mem),
        };
        let authz_stage = Arc::clone(&self.stages.authz_stage);
        let sc = Arc::clone(&self.short_circuits);
        match prev {
            None => Self::map_stage_error(sc, accepts_html, authz_stage(req_authz, policy)),
            Some(prior) => {
                let step_storage = match self.asgi_storage.try_clone() {
                    Ok(s) => s,
                    Err(mem) => return Effect::construction_refused(&self.asgi_storage, mem),
                };
                effect! {
                    bind;
                    storage: &self.asgi_storage,
                    program: prior,
                    body: move |()| match req_authz.try_clone() {
                        Ok(r) => Self::map_stage_error(
                            Arc::clone(&sc),
                            accepts_html,
                            authz_stage(r, policy.clone()),
                        ),
                        Err(mem) => Effect::construction_refused(&step_storage, mem),
                    },
                }
            }
        }
    }

    fn run_middleware_stages(
        &self,
        request: &Request,
    ) -> Effect<(), AsgiBridgeError, AsgiBridgeEnv> {
        if request.with_extensions(|ext| ext.get::<RouteKind>().copied()) == Some(RouteKind::Native)
        {
            return effect_sync! { storage: &self.asgi_storage, body: || (), };
        }

        let accepts_html = request_accepts_html(request);
        let method = request.method();
        let path = request.uri().path();
        let unsafe_method = is_unsafe_method(method);
        let (has_actor, matched_route_id) = request.with_extensions(|ext| {
            (
                ext.get::<SelfGrant>().is_some(),
                ext.get::<MatchedRouteId>().map(|id| id.0),
            )
        });

        let mut max_anon_prec: Option<RulePrecedence> = None;
        for route in &self.stages.routes {
            if route.allow_anonymous && route.matches(method, path, matched_route_id) {
                max_anon_prec =
                    Some(max_anon_prec.map_or(route.precedence, |prev| prev.max(route.precedence)));
            }
        }

        let mut need_auth = false;
        let mut route_needs_csrf = false;
        let mut any_active_protective = false;
        let mut req_sets: Vec<&[AuthorizationRequirement]> = Vec::new();
        for route in &self.stages.routes {
            if route.allow_anonymous || !route.matches(method, path, matched_route_id) {
                continue;
            }
            if max_anon_prec.is_some_and(|anon| route.precedence < anon) {
                continue;
            }
            any_active_protective = true;
            need_auth |= route.require_auth;
            route_needs_csrf |= route.require_csrf;
            if !route.policy_requirements.is_empty() {
                req_sets.push(route.policy_requirements.as_slice());
            }
        }

        if !any_active_protective && let Some(anon_prec) = max_anon_prec {
            for route in &self.stages.routes {
                if route.allow_anonymous
                    && route.precedence == anon_prec
                    && route.matches(method, path, matched_route_id)
                {
                    route_needs_csrf |= route.require_csrf;
                }
            }
        }

        if need_auth && !has_actor {
            return effect_from_result! {
                once;
                storage: &self.asgi_storage,
                result: Err(self.short_circuits.unauthorized(accepts_html)),
            };
        }

        let merged_policy = merge_route_policy(&req_sets);
        let need_csrf = unsafe_method
            && self.stages.antiforgery_stage.is_some()
            && (route_needs_csrf || (self.enforce_global_csrf_on_unsafe && has_actor));

        if !need_csrf && merged_policy.is_none() {
            return effect_sync! { storage: &self.asgi_storage, body: || (), };
        }

        let mut program = if need_csrf {
            self.stages
                .antiforgery_stage
                .as_ref()
                .map(|csrf_stage| self.build_csrf_check_effect(request, csrf_stage, accepts_html))
        } else {
            None
        };

        if let Some(policy) = merged_policy {
            program = Some(self.chain_authz_policy(program, request, policy, accepts_html));
        }

        let Some(final_program) = program else {
            return effect_sync! { storage: &self.asgi_storage, body: || (), };
        };
        final_program
    }
}

impl AsgiExtensionHook for IdentityAsgiHook {
    fn apply_to_server(
        &self,
        srv: Server<AsgiBridgeError, AsgiBridgeEnv>,
    ) -> Result<Server<AsgiBridgeError, AsgiBridgeEnv>, AsgiBridgeError> {
        let auth_storage = self.asgi_storage.try_clone().map_err(asgi_memory_error)?;
        let auth_hook = Arc::new(Self {
            inner: Arc::clone(&self.inner),
            stages: Arc::clone(&self.stages),
            short_circuits: Arc::clone(&self.short_circuits),
            asgi_storage: auth_storage,
            enforce_global_csrf_on_unsafe: self.enforce_global_csrf_on_unsafe,
        });
        let mw_hook = Arc::clone(&auth_hook);

        let pipe = pipeline! {
            before: move |request: Request| mw_hook.run_middleware_stages(&request),
        };
        let srv = server! {
            source: srv,
            before_environment: move |request: Request| auth_hook.run_auth_stages(request),
            middleware: pipe,
        };
        Ok(srv)
    }

    fn project_scope_extensions(&self, request: &Request, out: &mut Vec<OwnedExtensionEntry>) {
        let actor = request.with_extensions(|ext| ext.get::<SelfGrant>().cloned());
        let Some(actor) = actor else {
            return;
        };
        let protected = request.with_extensions(|ext| ext.get::<ProtectedRequestGrant>().cloned());
        let claims = request.with_extensions(|ext| ext.get::<ProjectedIdentityClaims>().cloned());

        let (user_id, username, roles, permissions, csrf_verified) = claims.map_or_else(
            || {
                (
                    actor.user_id(),
                    String::new(),
                    Vec::new(),
                    Vec::new(),
                    protected.is_some(),
                )
            },
            |c| {
                (
                    c.user_id,
                    c.username,
                    c.roles,
                    c.permissions,
                    c.csrf_verified || protected.is_some(),
                )
            },
        );
        let has_protected = protected.is_some();

        let Ok(grant_id) = self.inner.grants.try_insert(GrantEntry::ScopeBundle {
            actor,
            protected,
            username: username.clone(),
            roles: roles.clone(),
            permissions: permissions.clone(),
            csrf_verified,
        }) else {
            return;
        };
        let Ok(guard) = self.inner.grants.acquire_scope_guard(grant_id) else {
            let _ = self.inner.grants.release(grant_id);
            return;
        };
        let Ok(data) = self.inner.grants.encode_scope_payload(
            user_id,
            true,
            csrf_verified,
            has_protected,
            grant_id,
            &username,
            &roles,
            &permissions,
        ) else {
            drop(guard);
            return;
        };
        let Ok(opaque_usize) = usize::try_from(grant_id) else {
            drop(guard);
            return;
        };
        // Attach RAII regional guard onto `request` so `grant_id` automatically releases on request drop.
        request.insert_extension(guard);

        let opaque = opaque_usize as *mut c_void;
        out.push(OwnedExtensionEntry {
            extension_id: EXT_IDENTITY_GRANT,
            data,
            opaque_handle: opaque,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::backend::MemoryNativeBackend;
    use effect_server_identity::native::identity::models::{NewRole, UserName};
    use effect_server_identity::native::identity::store::RoleStore;
    use time::OffsetDateTime;

    #[test]
    fn resolve_role_display_names_paginates_past_100_roles()
    -> Result<(), Box<dyn std::error::Error>> {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;
        rt.block_on(async {
            let backend = MemoryNativeBackend::new(OffsetDateTime::now_utc);
            for idx in 0..105usize {
                let display = format!("RoleDisplay_{idx:03}");
                let new_role = NewRole::new(UserName::parse(display)?)?;
                let _ = backend.create_role(new_role).await?;
            }
            let first_page = backend.list_roles_page(None, ROLE_PAGE_BATCH_LIMIT).await?;
            let cursor = first_page
                .next()
                .ok_or("105 roles must continue onto page 2")?;
            let second_page = backend
                .list_roles_page(Some(cursor), ROLE_PAGE_BATCH_LIMIT)
                .await?;
            let page2_role = second_page
                .roles()
                .last()
                .ok_or("at least one role on page 2")?;
            let page2_norm = page2_role
                .normalized_name()
                .ok_or("normalized name")?
                .as_str()
                .to_owned();
            let page2_display = page2_role.name().ok_or("display name")?.as_str().to_owned();
            if page2_norm == page2_display {
                return Err("normalized and display role names should differ".into());
            }

            let mut roles = vec![page2_norm];
            resolve_role_display_names(&backend, &mut roles).await?;
            if roles != vec![page2_display] {
                return Err("resolved role display names did not match".into());
            }
            Ok(())
        })
    }
}
