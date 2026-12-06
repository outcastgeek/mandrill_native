//! The access guard flow.
//!
//! The guard flow owns the per-request access decision: public-surface bypass,
//! principal resolution, rule evaluation, and the allowed/denied outcome with the
//! response selected for the denial.
//!
//! # Behavior
//!
//! - A managed-surface guard skips the check when the surface is not managed (the
//!   public bypass) and otherwise applies the rule.
//! - An explicitly supplied principal wins over the injected resolver, exactly as the
//!   A supplied principal returns its non-nil argument first.
//! - A missing principal produces the configured unauthenticated response; with
//!   redirect allowed that response is the localized-login redirect, otherwise it is
//!   the unauthorized renderer.
//! - An absent rule allows an authenticated principal (the default
//!   allow); a present rule decides.
//! - A denied principal produces the forbidden renderer. When a renderer is absent,
//!   the plain status-text fallback is used.
//! - No mutation happens on denial: the flow produces a response value only, and the
//!   caller performs no further work when the outcome does not proceed.
//!
//! # Ownership provides the one-shot disposition guarantee
//!
//! The outcome is a single owned value with private state: only this module constructs
//! it, its response can be taken once by consuming the outcome, and the allowed/bypassed
//! states carry no response. Replay or forgery is unrepresentable rather than tracked
//! with runtime flags or pointers.
//!
//! # Injected identity capability
//!
//! The principal is supplied by a required [`PrincipalResolver`] captured by the
//! guard, or by the explicit principal option. The owner holds no global identity
//! context, no account endpoint and no identity store; authentication remains the
//! consumer's, and an authenticated principal is never by itself treated as a
//! permission.

use std::sync::Arc;

use effect::{Effect, effect, effect_sync, effect_try_sync, effect_using};
use effect_server::{BodyStatus, Reply, Request};
use http::StatusCode;

use super::principal::{AccessPrincipal, PrincipalAccessRule};
use super::responses::{AccessResponse, ManagedSurfaceAccessGuardOptions, fallback_status_reply};
use super::work::PreparedAccessWork;

/// Resolves the authenticated principal for one request.
///
/// The consumer supplies this capability from its own identity integration; the
/// resolver is a required argument of every guard, never an optional dependency, a
/// global or a runtime lookup.
pub type PrincipalResolver<E, R> =
    Arc<dyn Fn(&Request) -> Effect<Option<AccessPrincipal>, E, R> + Send + Sync + 'static>;

/// Configures one principal access check.
pub struct PrincipalAccessOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Explicit principal, which wins over the resolver.
    pub principal: Option<AccessPrincipal>,
    /// Rule deciding access; absent means an authenticated principal is allowed.
    pub can_access: Option<PrincipalAccessRule>,
    /// Response for an unauthenticated principal.
    pub redirect_unauthenticated: Option<AccessResponse<E, R>>,
    /// Response for an unauthenticated principal when redirecting is not allowed.
    pub render_unauthorized: Option<AccessResponse<E, R>>,
    /// Response for a denied principal.
    pub render_forbidden: Option<AccessResponse<E, R>>,
}

impl<E: Send + 'static, R: Send + Sync + 'static> Default for PrincipalAccessOptions<E, R> {
    fn default() -> Self {
        Self {
            principal: None,
            can_access: None,
            redirect_unauthenticated: None,
            render_unauthorized: None,
            render_forbidden: None,
        }
    }
}

/// Configures a reusable principal access guard.
pub struct PrincipalAccessGuardOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Rule deciding access; absent means an authenticated principal is allowed.
    pub can_access: Option<PrincipalAccessRule>,
    /// Response for an unauthenticated principal.
    pub redirect_unauthenticated: Option<AccessResponse<E, R>>,
    /// Response for an unauthenticated principal when redirecting is not allowed.
    pub render_unauthorized: Option<AccessResponse<E, R>>,
    /// Response for a denied principal.
    pub render_forbidden: Option<AccessResponse<E, R>>,
}

impl<E: Send + 'static, R: Send + Sync + 'static> Default for PrincipalAccessGuardOptions<E, R> {
    fn default() -> Self {
        Self {
            can_access: None,
            redirect_unauthenticated: None,
            render_unauthorized: None,
            render_forbidden: None,
        }
    }
}

/// The closed access outcome of one guard invocation.
///
/// The state is private: only this owner's flow constructs an outcome, and the
/// denial response can be taken exactly once by consuming it.
pub struct AccessOutcome<E: Send + 'static, R: Send + Sync + 'static> {
    state: Result<AccessAdmission, Reply<E, R>>,
}

/// The two successful admission classifications.
enum AccessAdmission {
    /// The rule admitted the principal.
    Allowed,
    /// The surface is public, so no rule ran.
    Bypassed,
}

impl<E, R> AccessOutcome<E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Whether the rule admitted the principal.
    #[must_use]
    pub const fn is_allowed(&self) -> bool {
        matches!(self.state, Ok(AccessAdmission::Allowed))
    }

    /// Whether the check was skipped because the surface is public.
    #[must_use]
    pub const fn is_bypassed(&self) -> bool {
        matches!(self.state, Ok(AccessAdmission::Bypassed))
    }

    /// Whether the caller may continue with the protected work.
    #[must_use]
    pub const fn proceeds(&self) -> bool {
        matches!(
            self.state,
            Ok(AccessAdmission::Allowed | AccessAdmission::Bypassed)
        )
    }

    /// Take the denial response, when access was not granted.
    #[must_use]
    pub fn into_response(self) -> Option<Reply<E, R>> {
        self.state.err()
    }

    /// An allowed outcome.
    const fn allowed() -> Self {
        Self {
            state: Ok(AccessAdmission::Allowed),
        }
    }

    /// A bypassed outcome.
    const fn bypassed() -> Self {
        Self {
            state: Ok(AccessAdmission::Bypassed),
        }
    }

    /// A denied outcome carrying the response.
    const fn denied(reply: Reply<E, R>) -> Self {
        Self { state: Err(reply) }
    }
}

/// A reusable principal access guard.
pub struct PrincipalAccessGuard<E: Send + 'static, R: Send + Sync + 'static> {
    options: PrincipalAccessGuardOptions<E, R>,
    resolver: PrincipalResolver<E, R>,
    pub(super) prepared: Option<Arc<PreparedAccessWork<E>>>,
}

/// A reusable principal access requirement with a fixed redirect policy.
pub struct PrincipalAccessRequirement<E: Send + 'static, R: Send + Sync + 'static> {
    pub(super) guard: PrincipalAccessGuard<E, R>,
    allow_redirect: bool,
}

/// A reusable managed-surface access guard.
pub struct ManagedSurfaceAccessGuard<E: Send + 'static, R: Send + Sync + 'static> {
    options: ManagedSurfaceAccessGuardOptions<E, R>,
    resolver: PrincipalResolver<E, R>,
    pub(super) prepared: Option<Arc<PreparedAccessWork<E>>>,
}

/// The validated unauthorized status for the fallback reply.
fn unauthorized_status() -> BodyStatus {
    BodyStatus::new(StatusCode::UNAUTHORIZED).unwrap_or(BodyStatus::Ok)
}

/// The validated forbidden status for the fallback reply.
fn forbidden_status() -> BodyStatus {
    BodyStatus::new(StatusCode::FORBIDDEN).unwrap_or(BodyStatus::Ok)
}

/// Render the configured response, or the plain status-text fallback.
fn render_access_response<E, R>(
    request: &Request,
    response: Option<&AccessResponse<E, R>>,
    fallback: BodyStatus,
) -> Effect<Reply<E, R>, E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    response.map_or_else(
        || effect_sync! { body: move || fallback_status_reply(fallback), },
        |render| render(request),
    )
}

/// Run one principal access check.
fn guard_principal_access<E, R>(
    request: &Request,
    options: PrincipalAccessOptions<E, R>,
    unauthenticated: Option<AccessResponse<E, R>>,
    resolver: &PrincipalResolver<E, R>,
    prepared: Option<Arc<PreparedAccessWork<E>>>,
) -> Effect<AccessOutcome<E, R>, E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let request_for_reservation = match request.try_clone() {
        Ok(request) => request,
        Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
    };
    let request = match request.try_clone() {
        Ok(request) => request,
        Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
    };
    let explicit = options.principal;
    let can_access = options.can_access;
    let render_forbidden = options.render_forbidden;
    let resolver = Arc::clone(resolver);
    let work = prepared.clone();
    let program = effect! {
        let explicit = explicit.clone();
        let can_access = can_access.clone();
        let resolver = resolver.clone();
        let unauthenticated = unauthenticated.clone();
        let render_forbidden = render_forbidden.clone();
        let resolver_for_lookup = resolver.clone();
        let can_access_for_rule = can_access.clone();
        let forbidden_for_render = render_forbidden.clone();
        let unauthorized_for_render = unauthenticated.clone();
        let work = work.clone();
        // The factory closure is reusable, so every value a nested step closure
        // captures is first copied into a factory-local slot. A nested step then
        // takes the slot, never the factory's own required input.
        let request = match request.try_clone() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
        let request_for_lookup = match request.try_clone() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
        let request_for_forbidden = match request.try_clone() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
        let request_for_unauthorized = match request.try_clone() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
        let resolved = match explicit.as_ref() {
            Some(principal) => Some(principal.clone()),
            None => {
                let found = resolver_for_lookup(&request_for_lookup)?;
                found
            }
        };
        let outcome = if let Some(principal) = resolved {
            if let Some(work) = &work {
                let checked = work.check_principal(&principal).map_err(|error| work.capacity_error(error));
                effect_try_sync! { once; body: move || checked, }?;
            }
            let allowed = can_access_for_rule.as_ref().is_none_or(|rule| rule(&principal));
            if allowed {
                AccessOutcome::allowed()
            } else {
                let reply = render_access_response(
                    &request_for_forbidden,
                    forbidden_for_render.as_ref(),
                    forbidden_status(),
                )?;
                AccessOutcome::denied(reply)
            }
        } else {
            let reply = render_access_response(
                &request_for_unauthorized,
                unauthorized_for_render.as_ref(),
                unauthorized_status(),
            )?;
            AccessOutcome::denied(reply)
        };
        outcome
    };
    let Some(prepared) = prepared else {
        return program;
    };
    let error_mapper = Arc::clone(&prepared);
    effect_using! {
        acquire: effect_try_sync! {
            body: move || prepared.reserve(&request_for_reservation),
            on_error: move |error| error_mapper.capacity_error(error),
        },
        body: move |_| program.clone(),
    }
}

/// Require a principal for a protected surface.
///
/// `allow_redirect` selects the localized-login redirect for an unauthenticated
/// principal; otherwise the unauthorized renderer is used.
pub fn require_principal_access<E, R>(
    request: &Request,
    allow_redirect: bool,
    options: PrincipalAccessOptions<E, R>,
    resolver: &PrincipalResolver<E, R>,
) -> Effect<AccessOutcome<E, R>, E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let unauthenticated = if allow_redirect {
        options.redirect_unauthenticated.clone()
    } else {
        options.render_unauthorized.clone()
    };
    guard_principal_access(request, options, unauthenticated, resolver, None)
}

/// Require a principal for a managed surface.
///
/// A surface that is not managed is public and bypasses the check. A managed surface
/// always uses the configured unauthenticated (login redirect) response.
pub fn require_managed_principal_access<E, R>(
    request: &Request,
    manage: bool,
    options: PrincipalAccessOptions<E, R>,
    resolver: &PrincipalResolver<E, R>,
) -> Effect<AccessOutcome<E, R>, E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    if !manage {
        return effect_sync! { body: AccessOutcome::<E, R>::bypassed, };
    }
    let unauthenticated = options.redirect_unauthenticated.clone();
    guard_principal_access(request, options, unauthenticated, resolver, None)
}

/// Construct a reusable principal access guard.
#[must_use]
pub fn new_principal_access_guard<E: Send + 'static, R: Send + Sync + 'static>(
    options: PrincipalAccessGuardOptions<E, R>,
    resolver: PrincipalResolver<E, R>,
) -> PrincipalAccessGuard<E, R> {
    PrincipalAccessGuard {
        options,
        resolver,
        prepared: None,
    }
}

/// Construct a reusable principal access requirement with a fixed redirect policy.
#[must_use]
pub fn new_principal_access_requirement<E: Send + 'static, R: Send + Sync + 'static>(
    options: PrincipalAccessGuardOptions<E, R>,
    allow_redirect: bool,
    resolver: PrincipalResolver<E, R>,
) -> PrincipalAccessRequirement<E, R> {
    PrincipalAccessRequirement {
        guard: new_principal_access_guard(options, resolver),
        allow_redirect,
    }
}

/// Construct a reusable managed-surface access guard.
#[must_use]
pub fn new_managed_surface_access_guard<E: Send + 'static, R: Send + Sync + 'static>(
    options: ManagedSurfaceAccessGuardOptions<E, R>,
    resolver: PrincipalResolver<E, R>,
) -> ManagedSurfaceAccessGuard<E, R> {
    ManagedSurfaceAccessGuard {
        options,
        resolver,
        prepared: None,
    }
}

impl<E, R> PrincipalAccessGuard<E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Require a principal for one request.
    pub fn require(
        &self,
        request: &Request,
        allow_redirect: bool,
    ) -> Effect<AccessOutcome<E, R>, E, R> {
        let options = PrincipalAccessOptions {
            principal: None,
            can_access: self.options.can_access.clone(),
            redirect_unauthenticated: self.options.redirect_unauthenticated.clone(),
            render_unauthorized: self.options.render_unauthorized.clone(),
            render_forbidden: self.options.render_forbidden.clone(),
        };
        let unauthenticated = if allow_redirect {
            options.redirect_unauthenticated.clone()
        } else {
            options.render_unauthorized.clone()
        };
        guard_principal_access(
            request,
            options,
            unauthenticated,
            &self.resolver,
            self.prepared.clone(),
        )
    }
}

impl<E, R> PrincipalAccessRequirement<E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Require a principal for one request under the configured redirect policy.
    pub fn require(&self, request: &Request) -> Effect<AccessOutcome<E, R>, E, R> {
        self.guard.require(request, self.allow_redirect)
    }
}

impl<E, R> ManagedSurfaceAccessGuard<E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Require a principal for one managed surface.
    ///
    /// `manage` is the surface's management flag; `can_manage` is the resource's
    /// rule or an absent rule, which allows an authenticated principal;
    /// `render_key` selects the key-based forbidden renderer when one was configured.
    pub fn require(
        &self,
        request: &Request,
        manage: bool,
        can_manage: Option<&PrincipalAccessRule>,
        render_key: bool,
    ) -> Effect<AccessOutcome<E, R>, E, R> {
        if !manage {
            return effect_sync! { body: AccessOutcome::<E, R>::bypassed, };
        }
        let forbidden = if render_key {
            self.options
                .render_forbidden_key
                .clone()
                .or_else(|| self.options.render_forbidden.clone())
        } else {
            self.options.render_forbidden.clone()
        };
        let options = PrincipalAccessOptions {
            principal: None,
            // The optional `CanAccess` rule passes straight through, so an
            // absent rule keeps the authenticated default-allow branch: the surface
            // still requires a principal, but any authenticated principal proceeds.
            can_access: can_manage.map(Arc::clone),
            redirect_unauthenticated: self.options.redirect_unauthenticated.clone(),
            render_unauthorized: None,
            render_forbidden: forbidden,
        };
        let unauthenticated = options.redirect_unauthenticated.clone();
        guard_principal_access(
            request,
            options,
            unauthenticated,
            &self.resolver,
            self.prepared.clone(),
        )
    }
}
