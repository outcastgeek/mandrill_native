//! Named lazy workflows over selected native manager interfaces.
//!
//! One workflow may acknowledge several native store transactions. Credential
//! algorithms, purpose validation and ceremony consumption remain native services;
//! application callbacks supply permission, delivery and public rendering policy.
//! Inputs move once, and no credential-bearing native aggregate is an HTTP view.

use crate::demand::{
    IdentityOperationDemand, IdentityRecipeDemand, composition_recipe_layout, layout_envelope,
    try_sync_once_recipe_layout,
};
use crate::services::{
    AcceptedDocument, AccountSelection, AccountSnapshot, AccountSnapshotMetadata, AccountSnapshots,
    ConsentSelection, ConsentStore, DeliverySelection, DurableRequests, JobSelection,
    NotificationSelection, RequestDomain, SessionSelection, StoredSessions, VersionedDocument,
};
use crate::{
    IdentityError,
    authority::{
        EnrollmentGrant, IdentityAuthority, PendingLoginGrant, PermissionDecision, PermissionGrant,
        PermissionOperation, PermissionTarget, RecentSelfGrant, RoleGrant, ScopeGrant, SelfGrant,
        VerifiedExternalGrant,
    },
    capabilities::{NativeBackend, StoreSelection},
    components::{
        BearerIssuance, BrowserComponents, NativeBackendRoleClaimsSource, PrincipalComponents,
        SessionIssuance,
    },
    definition::{
        IdentityComponents, IdentityDefinition, LoginInput, LoginOutcome,
        PreparedNonPasswordInvocation, RegistrationInput, complete_login,
    },
    policies::{
        AuthenticatorSelection, BrowserSelection, EmailSelection, ExternalSelection,
        PasskeySelection, PrincipalSelection, TicketSelection, TokenSelection,
    },
};
use effect::memory::{MemoryError, MetadataLock, SharedFrameValue};
use effect::{Effect, EffectConstruction, Exit, effect, effect_sync, effect_try_sync};
use identity_rs::identity::{
    IdentityResult,
    axum::browser::BrowserRequestSecurity,
    manager::{
        ExternalLoginSignInManager, PasskeySignInManager, PasswordSignInManager, RoleClaimManager,
        RoleLifecycleManager, RoleQueryableManager, SignInService,
        TwoFactorAuthenticatorSignInManager, TwoFactorRecoveryCodeSignInManager,
        TwoFactorTokenSignInManager, UserAuthenticationTokenManager, UserAuthenticatorKeyManager,
        UserEmailManager, UserLifecycleManager, UserLoginManager, UserManagerConfiguration,
        UserPasskeyChallengeManager, UserPasskeyManager, UserPasswordManager,
        UserPhoneNumberManager, UserQueryableManager, UserRoleManager, UserTokenManager,
        UserTwoFactorManager, UserTwoFactorRecoveryCodeManager, UserTwoFactorTokenManager,
    },
    models::{
        AuthenticatorKey, EmailAddress, IdentityClaim, IdentityRole, IdentityUser, LoginProvider,
        PasskeyCredentialId, PasskeyName, PhoneNumber, ProviderKey, RecoveryCode, RoleId, UserId,
        UserName,
    },
    passkeys::{
        CollectedClientData, PasskeyAssertionResponse, PasskeyPolicy, PasskeyRegistrationResponse,
        PublicKeyCredentialCreationOptions, PublicKeyCredentialRequestOptions,
    },
    ticket::CookieSessionService,
    tokens::{TokenProviderName, UserTokenProvider, UserTokenProviderRegistry},
};
use std::{
    future::Future,
    num::{NonZeroU16, NonZeroUsize},
    sync::Arc,
};

/// Associated configured native account service, without requiring a built-in manager.
type Users<N> = <N as SignInService>::UserManager;

/// Exact administrative operation and application permission action/resource.
/// These caller-owned values are revalidated against the supplied grant before use.
pub struct AccountAction {
    /// Typed operation that the privately minted grant must authorize.
    pub operation: PermissionOperation,
    /// Application action supplied unchanged to its permission decision callback.
    pub action: Arc<str>,
    /// Application resource supplied unchanged to its permission decision callback.
    pub resource: Arc<str>,
}

/// Deliberately small public account representation with no credential/security bytes.
#[derive(Debug, serde::Serialize)]
pub struct AccountView {
    /// Stable ID for application routing and ownership checks.
    pub id: UserId,
    /// Optional public display name selected from current persisted state.
    pub user_name: Option<String>,
    /// Contact visible only to the authorized self or administrator invoking the view.
    pub email: Option<String>,
    /// Native acknowledgment of email confirmation.
    pub email_confirmed: bool,
    /// Optional authorized account contact.
    pub phone_number: Option<String>,
    /// Native acknowledgment of phone confirmation.
    pub phone_number_confirmed: bool,
    /// Public factor configuration, never its secret or recovery hashes.
    pub two_factor_enabled: bool,
}
impl AccountView {
    /// Convert only explicitly listed public fields; no security persistence codec is used.
    #[must_use]
    pub fn from_user(user: &IdentityUser) -> Self {
        Self {
            id: user.id(),
            user_name: user.user_name().map(|value| value.as_str().to_owned()),
            email: user.email().map(|value| value.as_str().to_owned()),
            email_confirmed: user.email_confirmed(),
            phone_number: user.phone_number().map(|value| value.as_str().to_owned()),
            phone_number_confirmed: user.phone_number_confirmed(),
            two_factor_enabled: user.two_factor_enabled(),
        }
    }
}
/// Bounded authorized enumeration result, detached from its completed database read.
#[derive(Debug, serde::Serialize)]
pub struct AccountViewPage {
    /// Only records whose application-owned per-record policy permitted emission.
    pub accounts: Vec<AccountView>,
    /// Stable exclusive native continuation, including filtered records.
    pub next: Option<UserId>,
}
/// Public role view excludes concurrency/security persistence representation.
#[derive(Debug, serde::Serialize)]
pub struct RoleView {
    /// Stable native role identity.
    pub id: RoleId,
    /// Authorized display label only.
    pub name: Option<String>,
}
impl RoleView {
    /// Convert only selected public native role fields.
    #[must_use]
    pub fn from_role(role: &IdentityRole) -> Self {
        Self {
            id: role.id(),
            name: role.name().map(|name| name.as_str().to_owned()),
        }
    }
}
/// Finite role page with detached authorized views.
#[derive(Debug, serde::Serialize)]
pub struct RoleViewPage {
    /// Current authorized role views.
    pub roles: Vec<RoleView>,
    /// Exclusive stable native continuation across filtered records.
    pub next: Option<RoleId>,
}
/// Secret password change input, owned by one execution.
pub struct PasswordChange {
    /// Private recent verification, minted by a real native completed sign-in.
    pub grant: RecentSelfGrant,
    /// Existing secret verified by the selected native password manager.
    pub current_password: String,
    /// New secret validated/hashed by the retained native policy.
    pub new_password: String,
}
/// Purpose-bound password recovery completion; caller ID is lookup, never proof.
pub struct PasswordRecovery {
    /// Typed account lookup identity.
    pub user_id: UserId,
    /// Native reset-purpose token verified before any credential mutation.
    pub token: String,
    /// New selected-policy password.
    pub new_password: String,
}
/// One owned pending primary proof and authenticator answer.
pub struct AuthenticatorCompletion {
    /// Cannot be constructed from an arbitrary user/ticket by HTTP callers.
    pub pending: PendingLoginGrant,
    /// Submitted code; native selected provider performs actual verification.
    pub code: String,
    /// Explicit session persistence preference.
    pub persistent: bool,
}
/// One owned pending primary proof and native one-use recovery answer.
pub struct RecoveryCodeCompletion {
    /// Real primary proof from the native sign-in service.
    pub pending: PendingLoginGrant,
    /// Validated native recovery code; storage consumes its hash atomically.
    pub code: RecoveryCode,
    /// Explicit session persistence preference.
    pub persistent: bool,
}
/// One selected named factor answer bound to real native primary evidence.
pub struct RegistryFactorCompletion {
    /// Privately minted primary proof, with current owner/version and freshness checks.
    pub pending: PendingLoginGrant,
    /// Typed selected registry key; unknown or ineligible providers fail natively.
    pub provider: TokenProviderName,
    /// Original submitted answer, moved once without Debug/Clone.
    pub code: String,
    /// Explicit selected session persistence preference.
    pub persistent: bool,
}
/// Enrollment response tied to the original stored ceremony and recent verification.
pub struct PasskeyEnrollment {
    /// Private recent/ceremony binding returned by `begin_passkey_enrollment`.
    pub grant: EnrollmentGrant,
    /// Original browser bytes moved into one native attestation operation.
    pub response: PasskeyRegistrationResponse,
    /// Optional caller-selected display label, not verification policy.
    pub name: Option<PasskeyName>,
}
/// Native acknowledgment expressed in the normal typed error channel.
fn acknowledged(result: IdentityResult) -> Result<(), IdentityError> {
    if result.succeeded() {
        Ok(())
    } else {
        Err(IdentityError::Native(result))
    }
}
/// Revalidate a self grant and load the current native manager aggregate in one read
/// (including selected personal-data protection), seeding the invocation cache when
/// no user mutation occurred during the load.
async fn revalidate_manager_user<B: NativeBackend, U: UserLifecycleManager>(
    authority: &IdentityAuthority<B>,
    manager: &U,
    grant: &SelfGrant,
) -> Result<IdentityUser, IdentityError> {
    authority.check_self_grant_header(grant)?;
    let epoch_before = authority.current_user_epoch();
    let current = manager
        .find_by_id(&grant.user_id())
        .await
        .map_err(IdentityError::Native)?
        .ok_or(IdentityError::Unauthorized)?;
    IdentityAuthority::<B>::check_self_grant_stamps(grant, &current)?;
    if let Some(epoch) = epoch_before {
        authority.seed_invocation_cache_if_unchanged(epoch, &current);
    }
    Ok(current)
}

/// Revalidate a recent self grant and load the current native manager aggregate in one read.
async fn revalidate_recent_manager_user<B: NativeBackend, U: UserLifecycleManager>(
    authority: &IdentityAuthority<B>,
    manager: &U,
    grant: &RecentSelfGrant,
) -> Result<IdentityUser, IdentityError> {
    authority.check_recent_grant_header(grant)?;
    let actor = grant.actor();
    let epoch_before = authority.current_user_epoch();
    let current = manager
        .find_by_id(&actor.user_id())
        .await
        .map_err(IdentityError::Native)?
        .ok_or(IdentityError::Unauthorized)?;
    IdentityAuthority::<B>::check_self_grant_stamps(actor, &current)?;
    if let Some(epoch) = epoch_before {
        authority.seed_invocation_cache_if_unchanged(epoch, &current);
    }
    Ok(current)
}

/// Forces current native stamp validation rather than accepting a periodic skip,
/// capturing the verified user aggregate so callers avoid a second persistence read.
struct CurrentTicketValidator<'a, B, U, P> {
    /// Scoped native backend supplying role-attached claims during principal construction.
    backend: &'a B,
    /// Current persisted user/security-stamp source for this invocation.
    users: &'a U,
    /// Original selected claim mapping and native principal factory.
    policy: &'a P,
    /// Selected native UTC callable used for strict ticket/stamp validation.
    clock: crate::authority::IdentityClock,
    /// Verified user captured during `validate_ticket` so callers reuse the exact aggregate.
    verified: std::sync::Mutex<Option<IdentityUser>>,
}
impl<'a, B, U, P> CurrentTicketValidator<'a, B, U, P> {
    /// Construct a strict current-stamp ticket validator.
    const fn new(
        backend: &'a B,
        users: &'a U,
        policy: &'a P,
        clock: crate::authority::IdentityClock,
    ) -> Self {
        Self {
            backend,
            users,
            policy,
            clock,
            verified: std::sync::Mutex::new(None),
        }
    }
    /// Take the verified user recorded during ticket validation, if any.
    fn take_verified(&self) -> Option<IdentityUser> {
        self.verified
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
}
impl<
    B: NativeBackend,
    U: identity_rs::identity::principal::security_stamp::SecurityStampUserAccessor,
    P: PrincipalComponents<U>,
> identity_rs::identity::ticket::AuthenticationTicketValidator
    for CurrentTicketValidator<'_, B, U, P>
{
    /// Require explicit valid ticket UTC bounds and current native persisted security-stamp verification.
    async fn validate_ticket(
        &self,
        ticket: identity_rs::identity::ticket::AuthenticationTicket,
    ) -> Result<
        identity_rs::identity::ticket::TicketValidationOutcome,
        identity_rs::identity::ticket::TicketError,
    > {
        use identity_rs::identity::ticket::{TicketError, TicketValidationOutcome};
        let now = self.clock.now();
        if ticket
            .properties()
            .issued_utc()
            .is_none_or(|issued| issued > now)
            || ticket
                .properties()
                .expires_utc()
                .is_none_or(|expires| expires <= now)
        {
            return Ok(TicketValidationOutcome::Rejected);
        }
        let claims_options = self.policy.claims_options();
        let Some(user) = self
            .users
            .find_user_by_principal(ticket.principal(), claims_options)
            .await
            .map_err(|_| TicketError::ValidationFailed)?
        else {
            return Ok(TicketValidationOutcome::Rejected);
        };
        let stamp = ticket
            .principal()
            .find_first_value(&claims_options.security_stamp_claim_type);
        let valid = self
            .users
            .validate_security_stamp(&user, stamp)
            .await
            .map_err(|_| TicketError::ValidationFailed)?;
        if !valid {
            return Ok(TicketValidationOutcome::Rejected);
        }
        let role_source = NativeBackendRoleClaimsSource::new(self.backend);
        let principal = self
            .policy
            .create_with_roles(self.users, &role_source, &user)
            .await
            .map_err(|_| TicketError::ValidationFailed)?;
        *self
            .verified
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(user);
        Ok(TicketValidationOutcome::Accepted(
            ticket.with_principal(principal),
        ))
    }
}

/// Internal cookie verification result retaining the verified user aggregate for request caching.
enum VerifiedCookie {
    /// Selected cookie absent.
    Missing,
    /// Native verification rejected the cookie and produced a deletion header.
    Rejected {
        /// Native deletion header emitted for the rejected session cookie.
        removal: http::HeaderValue,
    },
    /// Accepted native ticket, self grant, optional renewal header, and verified user aggregate.
    Authenticated {
        /// Accepted native ticket retained without cloning credential contents.
        ticket: Arc<identity_rs::identity::ticket::AuthenticationTicket>,
        /// Private current self grant minted after trusted verification.
        actor: SelfGrant,
        /// Optional native cookie-renewal header from accepted authentication.
        renewal: Option<http::HeaderValue>,
        /// Verified user aggregate captured during ticket validation.
        user: Box<IdentityUser>,
        /// User-mutation epoch observed prior to ticket validation.
        epoch_before: Option<u64>,
    },
}

/// Verify cookie headers through the selected ticket service and current-stamp validator once.
async fn verify_cookie_headers<B, N, P>(
    native: &N,
    headers: &http::HeaderMap,
    authority: &IdentityAuthority<B>,
    policies: &P,
) -> Result<VerifiedCookie, IdentityError>
where
    B: NativeBackend,
    N: SignInService,
    Users<N>: identity_rs::identity::principal::security_stamp::SecurityStampUserAccessor,
    P: TicketSelection + PrincipalSelection + Sync,
    P::Service: CookieSessionService,
    P::Principal: PrincipalComponents<Users<N>>,
{
    use identity_rs::identity::principal::security_stamp::SecurityStampUserAccessor;
    use identity_rs::identity::ticket::CookieSessionResult;
    let principal = policies.principal_policy()?;
    let validator = CurrentTicketValidator::new(
        authority.backend(),
        native.user_manager(),
        principal,
        authority.clock(),
    );
    let epoch_before = authority.current_user_epoch();
    match policies
        .ticket_service()?
        .authenticate_with_validator(headers, &validator)
        .await
        .map_err(IdentityError::Ticket)?
    {
        CookieSessionResult::Missing => Ok(VerifiedCookie::Missing),
        CookieSessionResult::Rejected { removal } => Ok(VerifiedCookie::Rejected { removal }),
        CookieSessionResult::Authenticated { ticket, renewal } => {
            let user = if let Some(user) = validator.take_verified() {
                user
            } else {
                let user = native
                    .user_manager()
                    .find_user_by_principal(ticket.principal(), principal.claims_options())
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Unauthorized)?;
                if !native
                    .user_manager()
                    .validate_security_stamp(
                        &user,
                        ticket.principal().find_first_value(
                            &principal.claims_options().security_stamp_claim_type,
                        ),
                    )
                    .await
                    .map_err(IdentityError::Native)?
                {
                    return Err(IdentityError::StaleGrant);
                }
                user
            };
            let actor = authority.bind_verified_user(&user, epoch_before).await?;
            Ok(VerifiedCookie::Authenticated {
                ticket: Arc::new(ticket),
                actor,
                renewal,
                user: Box::new(user),
                epoch_before,
            })
        }
    }
}

/// Synchronous preflight outcome for `selected_bearer_stage` and `prepared_bearer_stage`.
enum SelectedBearerPreflight {
    /// Missing header, non-UTF-8 value, wrong scheme, or invalid bearer token format.
    Ignore,
    /// Repeated `Authorization` headers or non-`InvalidToken` bearer parse error.
    Reject(IdentityError),
    /// Parsed bearer token owner ready for async user lookup and validation.
    Parsed(UserId),
}

/// Inspect `Authorization` header synchronously before boxing or invoking native storage.
fn selected_bearer_preflight(request: &effect_server::Request) -> SelectedBearerPreflight {
    let mut values = request
        .headers()
        .get_all(http::header::AUTHORIZATION)
        .iter();
    let Some(header) = values.next() else {
        return SelectedBearerPreflight::Ignore;
    };
    if values.next().is_some() {
        return SelectedBearerPreflight::Reject(IdentityError::Policy(
            http::StatusCode::BAD_REQUEST,
        ));
    }
    let Ok(text) = header.to_str() else {
        return SelectedBearerPreflight::Ignore;
    };
    let Some((scheme, token)) = text.split_once(' ') else {
        return SelectedBearerPreflight::Ignore;
    };
    if !scheme.eq_ignore_ascii_case("Bearer") {
        return SelectedBearerPreflight::Ignore;
    }
    match identity_rs::identity::tokens::parse_bearer_token(token) {
        Ok(parsed) => SelectedBearerPreflight::Parsed(parsed.user_id()),
        Err(identity_rs::identity::tokens::BearerTokenError::InvalidToken) => {
            SelectedBearerPreflight::Ignore
        }
        Err(error) => SelectedBearerPreflight::Reject(IdentityError::Bearer(error)),
    }
}

/// Convert a native authorization decision into the expected policy error channel.
const fn map_authorization_decision(
    decision: identity_rs::identity::axum::AuthorizationDecision,
) -> Result<(), IdentityError> {
    use identity_rs::identity::axum::AuthorizationDecision;
    match decision {
        AuthorizationDecision::Allowed => Ok(()),
        AuthorizationDecision::Challenged => {
            Err(IdentityError::Policy(http::StatusCode::UNAUTHORIZED))
        }
        AuthorizationDecision::Forbidden => Err(IdentityError::Policy(http::StatusCode::FORBIDDEN)),
    }
}

/// Reject repeated Authorization fields and enforce the selected aggregate header
/// name/value byte bound before credential decoding.
fn check_auth_header(
    request: &effect_server::Request,
    header: &http::HeaderName,
    maximum: NonZeroUsize,
) -> Result<(), IdentityError> {
    use effect::memory::{Bytes, MemoryError};
    let values = request.headers().get_all(header);
    if *header == http::header::AUTHORIZATION && values.iter().nth(1).is_some() {
        return Err(IdentityError::Policy(http::StatusCode::BAD_REQUEST));
    }
    let limit = Bytes::new(maximum.get());
    let mut total = Bytes::new(0);
    for value in &values {
        let add = Bytes::new(header.as_str().len()).checked_add(Bytes::new(value.as_bytes().len()));
        total = add
            .and_then(|add| total.checked_add(add))
            .map_err(|error| IdentityError::Input(effect_server::ServerError::Memory(error)))?;
        if total > limit {
            return Err(IdentityError::Input(effect_server::ServerError::Memory(
                MemoryError::ValueTooLarge {
                    requested: total,
                    capacity: limit,
                },
            )));
        }
    }
    Ok(())
}

/// Trusted native cookie verification result; only accepted current state carries authority.
pub enum CookieAuthentication {
    /// Selected cookie absent.
    Missing,
    /// Native format/current-state verification rejected it and requires removal.
    /// Native cookie-removal header returned after cookie verification rejection.
    Rejected {
        /// Native deletion header emitted for the rejected session cookie.
        removal: http::HeaderValue,
    },
    /// Trusted native accepted ticket and privately issued current self grant.
    Authenticated {
        /// Accepted native ticket retained without cloning credential contents.
        ticket: Arc<identity_rs::identity::ticket::AuthenticationTicket>,
        /// Private current self grant minted only after trusted verification.
        actor: SelfGrant,
        /// Optional native cookie-renewal header from accepted authentication.
        renewal: Option<http::HeaderValue>,
    },
}
/// Native secret credentials plus explicit selected transport lifetime. Debug is
/// unavailable and serialization is intended only for an authorized bearer response.
pub struct IssuedBearer {
    /// Original native access/refresh credentials, moved once without secret cloning.
    tokens: identity_rs::identity::tokens::BearerTokenSet,
    /// Explicit selected transport advertisement aligned with native provider expiry.
    lifetime: std::num::NonZeroU64,
}
impl serde::Serialize for IssuedBearer {
    /// Serialize only the explicitly selected bearer response fields, borrowing native credential bytes.
    fn serialize<T: serde::Serializer>(&self, serializer: T) -> Result<T::Ok, T::Error> {
        use serde::ser::SerializeStruct;
        let mut value = serializer.serialize_struct("IssuedBearer", 4)?;
        value.serialize_field("token_type", self.tokens.token_type())?;
        value.serialize_field("access_token", self.tokens.access_token())?;
        value.serialize_field("expires_in", &self.lifetime.get())?;
        value.serialize_field("refresh_token", self.tokens.refresh_token())?;
        value.end()
    }
}
/// Construct selected native principal/properties only after current verification.
async fn session_ticket<B: NativeBackend, U: Send + Sync, P: PrincipalComponents<U>, T: SessionIssuance>(
    backend: &B,
    users: &U,
    user: &IdentityUser,
    original: &identity_rs::identity::ticket::AuthenticationTicket,
    principal: &P,
    settings: &T,
    clock: crate::authority::IdentityClock,
) -> Result<identity_rs::identity::ticket::AuthenticationTicket, IdentityError> {
    let role_source = NativeBackendRoleClaimsSource::new(backend);
    let claims = principal
        .create_with_roles(users, &role_source, user)
        .await
        .map_err(IdentityError::Native)?;
    let issued = clock.now();
    let expires = issued
        .checked_add(settings.lifetime())
        .ok_or(IdentityError::Configuration("session expiry overflow"))?;
    Ok(
        identity_rs::identity::ticket::AuthenticationTicket::with_scheme(
            claims,
            original.authentication_scheme(),
        )
        .with_properties(
            identity_rs::identity::ticket::AuthenticationProperties::new()
                .with_issued_utc(issued)
                .with_expires_utc(expires)
                .with_is_persistent(original.properties().is_persistent())
                .with_allow_refresh(settings.allow_refresh()),
        ),
    )
}

impl<S: StoreSelection, C, P, M> IdentityDefinition<S, C, P, M>
where
    C: IdentityComponents<S::Backend, P>,
    P: Send + Sync + 'static,
    M: Send + Sync + 'static,
{
    /// Register through selected native validation, asynchronous password work and
    /// actual configured store. Registration itself never mints authentication.
    pub fn register<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        input: RegistrationInput,
    ) -> Effect<AccountView, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserPasswordManager,
    {
        self.invoke_once(storage, input, |native, input, _, _| async move {
            let user = native
                .user_manager()
                .create_with_password(input.user, &input.password)
                .await
                .map_err(IdentityError::Native)?;
            Ok(AccountView::from_user(&user))
        })
    }
    /// Resolve selected normalization, verify password, enforce admission/lockout
    /// and preserve rejected/pending/completed native outcomes without bypassing MFA.
    pub fn login<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        input: LoginInput,
    ) -> Effect<LoginOutcome, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: PasswordSignInManager,
    {
        self.invoke_once(storage, input, |native, input, authority, _| async move {
            let session = native
                .password_sign_in_session_by_name(
                    &input.user_name,
                    &input.password,
                    input.persistent,
                    input.lockout_on_failure,
                )
                .await
                .map_err(IdentityError::Native)?;
            complete_login(&authority, session).await
        })
    }
    /// Reload current version-bound self state immediately before emitting its safe view.
    pub fn account<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: SelfGrant,
    ) -> Effect<AccountView, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserLifecycleManager,
    {
        self.invoke_non_password_once(storage, grant, |native, grant, authority, _| async move {
            let user = revalidate_manager_user(&authority, native.user_manager(), &grant).await?;
            Ok(AccountView::from_user(&user))
        })
    }
    /// Change a password after recent verification, with native old-secret validation
    /// and expected-version mutation. The returned acknowledgment invalidates old grants.
    pub fn change_password<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        input: PasswordChange,
    ) -> Effect<AccountView, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserPasswordManager,
    {
        self.invoke_once(storage, input, |native, input, authority, _| async move {
            let user =
                revalidate_recent_manager_user(&authority, native.user_manager(), &input.grant)
                    .await?;
            let user = native
                .user_manager()
                .change_password(user, &input.current_password, &input.new_password)
                .await
                .map_err(IdentityError::Native)?;
            Ok(AccountView::from_user(&user))
        })
    }
    /// Remove the password only with recent self proof; native expected-version
    /// security invalidation remains authoritative.
    pub fn remove_password<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RecentSelfGrant,
    ) -> Effect<AccountView, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserPasswordManager,
    {
        self.invoke_non_password_once(storage, grant, |native, grant, authority, _| async move {
            let user =
                revalidate_recent_manager_user(&authority, native.user_manager(), &grant).await?;
            let user = native
                .user_manager()
                .remove_password(user)
                .await
                .map_err(IdentityError::Native)?;
            Ok(AccountView::from_user(&user))
        })
    }
    /// Generate reset-purpose evidence through the selected D18 token provider.
    /// Trusted delivery adapters consume this secret result; HTTP renderers must
    /// apply their anti-enumeration policy and never expose it in a public response.
    pub fn password_recovery_token<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        user_id: UserId,
    ) -> Effect<Option<String>, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserTokenManager,
        P: TokenSelection,
        P::Provider: UserTokenProvider<IdentityUser>,
    {
        self.invoke_non_password_once(storage, user_id, |native, id, _, policies| async move {
            let provider = policies.token_provider()?;
            let Some(user) = native
                .user_manager()
                .find_by_id(&id)
                .await
                .map_err(IdentityError::Native)?
            else {
                return Ok(None);
            };
            native
                .user_manager()
                .generate_password_reset_token(&user, provider)
                .await
                .map(Some)
                .map_err(IdentityError::Native)
        })
    }
    /// Verify the selected native reset purpose before changing persisted credentials.
    pub fn recover_password<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        input: PasswordRecovery,
    ) -> Effect<AccountView, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserTokenManager,
        P: TokenSelection,
        P::Provider: UserTokenProvider<IdentityUser>,
    {
        self.invoke_once(storage, input, |native, input, _, policies| async move {
            let provider = policies.token_provider()?;
            let user = native
                .user_manager()
                .find_by_id(&input.user_id)
                .await
                .map_err(IdentityError::Native)?
                .ok_or(IdentityError::Unauthorized)?;
            let user = native
                .user_manager()
                .reset_password(user, provider, &input.token, &input.new_password)
                .await
                .map_err(IdentityError::Native)?;
            Ok(AccountView::from_user(&user))
        })
    }
    /// Complete MFA with current owner/version-bound primary evidence and the
    /// authenticator provider retained in the selected native composition.
    pub fn complete_authenticator<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        input: AuthenticatorCompletion,
    ) -> Effect<LoginOutcome, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: TwoFactorAuthenticatorSignInManager,
    {
        self.invoke_non_password_once(storage, input, |native, input, authority, _| async move {
            authority.validate_pending(&input.pending).await?;
            if input.pending.external.is_some() {
                return Err(IdentityError::Configuration(
                    "external factor completion requires its token acknowledgment workflow",
                ));
            }
            let session = native
                .two_factor_authenticator_sign_in_session(
                    input.pending.native()?,
                    &input.code,
                    input.persistent,
                )
                .await
                .map_err(IdentityError::Native)?;
            complete_login(&authority, session).await
        })
    }
    /// Redeem one native recovery hash before completing authentication. No cloned
    /// pending receipt can establish database one-use semantics.
    pub fn complete_recovery_code<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        input: RecoveryCodeCompletion,
    ) -> Effect<LoginOutcome, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: TwoFactorRecoveryCodeSignInManager,
    {
        self.invoke_non_password_once(storage, input, |native, input, authority, _| async move {
            authority.validate_pending(&input.pending).await?;
            if input.pending.external.is_some() {
                return Err(IdentityError::Configuration(
                    "external factor completion requires its token acknowledgment workflow",
                ));
            }
            let session = native
                .two_factor_recovery_code_sign_in_session(
                    input.pending.native()?,
                    input.code.as_str(),
                    input.persistent,
                )
                .await
                .map_err(IdentityError::Native)?;
            complete_login(&authority, session).await
        })
    }
    /// Complete an external primary proof with the selected native authenticator;
    /// acknowledge the original verified provider tokens only after actual completion.
    pub fn complete_external_authenticator<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        input: AuthenticatorCompletion,
    ) -> Effect<LoginOutcome, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: TwoFactorAuthenticatorSignInManager + ExternalLoginSignInManager,
    {
        self.invoke_non_password_once(
            storage,
            input,
            |native, mut input, authority, _| async move {
                authority.validate_pending(&input.pending).await?;
                let external = input
                    .pending
                    .external
                    .take()
                    .ok_or(IdentityError::Unauthorized)?;
                authority.validate_external(&external)?;
                let session = native
                    .two_factor_authenticator_sign_in_session(
                        input.pending.native()?,
                        &input.code,
                        input.persistent,
                    )
                    .await
                    .map_err(IdentityError::Native)?;
                if session.completed().is_some() {
                    acknowledged(
                        native
                            .update_external_authentication_tokens(external.evidence.info())
                            .await,
                    )?;
                }
                complete_login(&authority, session).await
            },
        )
    }
    /// Consume a native one-use recovery code for external primary evidence and
    /// acknowledge its original provider tokens only on completed authentication.
    pub fn complete_external_recovery_code<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        input: RecoveryCodeCompletion,
    ) -> Effect<LoginOutcome, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: TwoFactorRecoveryCodeSignInManager + ExternalLoginSignInManager,
    {
        self.invoke_non_password_once(
            storage,
            input,
            |native, mut input, authority, _| async move {
                authority.validate_pending(&input.pending).await?;
                let external = input
                    .pending
                    .external
                    .take()
                    .ok_or(IdentityError::Unauthorized)?;
                authority.validate_external(&external)?;
                let session = native
                    .two_factor_recovery_code_sign_in_session(
                        input.pending.native()?,
                        input.code.as_str(),
                        input.persistent,
                    )
                    .await
                    .map_err(IdentityError::Native)?;
                if session.completed().is_some() {
                    acknowledged(
                        native
                            .update_external_authentication_tokens(external.evidence.info())
                            .await,
                    )?;
                }
                complete_login(&authority, session).await
            },
        )
    }
    /// Verify the exact named provider from the retained native registry, then
    /// reapply current native admission/factor policy before returning completion.
    pub fn complete_registry_factor<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        input: RegistryFactorCompletion,
    ) -> Effect<LoginOutcome, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: TwoFactorTokenSignInManager,
        P: TokenSelection,
        P::Provider: UserTokenProviderRegistry<IdentityUser>,
    {
        self.invoke_non_password_once(
            storage,
            input,
            |native, input, authority, policies| async move {
                authority.validate_pending(&input.pending).await?;
                if input.pending.external.is_some() {
                    return Err(IdentityError::Configuration(
                        "external factor completion requires its token acknowledgment workflow",
                    ));
                }
                let session = native
                    .two_factor_sign_in_session_from_registry(
                        input.pending.native()?,
                        policies.token_provider()?,
                        &input.provider,
                        &input.code,
                        input.persistent,
                    )
                    .await
                    .map_err(IdentityError::Native)?;
                complete_login(&authority, session).await
            },
        )
    }
    /// Complete externally verified primary evidence with the selected named native
    /// factor, acknowledging original provider tokens after actual completion.
    pub fn complete_external_registry_factor<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        input: RegistryFactorCompletion,
    ) -> Effect<LoginOutcome, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: TwoFactorTokenSignInManager + ExternalLoginSignInManager,
        P: TokenSelection,
        P::Provider: UserTokenProviderRegistry<IdentityUser>,
    {
        self.invoke_non_password_once(
            storage,
            input,
            |native, mut input, authority, policies| async move {
                authority.validate_pending(&input.pending).await?;
                let external = input
                    .pending
                    .external
                    .take()
                    .ok_or(IdentityError::Unauthorized)?;
                authority.validate_external(&external)?;
                let session = native
                    .two_factor_sign_in_session_from_registry(
                        input.pending.native()?,
                        policies.token_provider()?,
                        &input.provider,
                        &input.code,
                        input.persistent,
                    )
                    .await
                    .map_err(IdentityError::Native)?;
                if session.completed().is_some() {
                    acknowledged(
                        native
                            .update_external_authentication_tokens(external.evidence.info())
                            .await,
                    )?;
                }
                complete_login(&authority, session).await
            },
        )
    }
    /// Enumerate currently eligible native registry providers under real primary
    /// evidence; this does not issue session or recent-self authentication.
    pub fn pending_factor_providers<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        pending: PendingLoginGrant,
    ) -> Effect<(PendingLoginGrant, Vec<TokenProviderName>), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserTwoFactorTokenManager,
        P: TokenSelection,
        P::Provider: UserTokenProviderRegistry<IdentityUser>,
    {
        self.invoke_non_password_once(
            storage,
            pending,
            |native, pending, authority, policies| async move {
                authority.validate_pending(&pending).await?;
                let providers = native
                    .user_manager()
                    .get_valid_two_factor_providers_from_registry(
                        pending.native()?.user(),
                        policies.token_provider()?,
                    )
                    .await
                    .map_err(IdentityError::Native)?;
                authority.validate_pending(&pending).await?;
                Ok((pending, providers))
            },
        )
    }
    /// Generate only an eligible selected native factor token after real primary
    /// verification. Return the owned receipt with the secret for a trusted delivery
    /// callback; public rendering policy must not expose a factor intended for delivery.
    pub fn pending_factor_token<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        pending: PendingLoginGrant,
        provider: TokenProviderName,
    ) -> Effect<(PendingLoginGrant, String), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserTwoFactorTokenManager,
        P: TokenSelection,
        P::Provider: UserTokenProviderRegistry<IdentityUser>,
    {
        self.invoke_non_password_once(
            storage,
            (pending, provider),
            |native, (pending, provider), authority, policies| async move {
                authority.validate_pending(&pending).await?;
                let token = native
                    .user_manager()
                    .generate_two_factor_token_from_registry(
                        pending.native()?.user(),
                        policies.token_provider()?,
                        &provider,
                    )
                    .await
                    .map_err(IdentityError::Native)?;
                authority.validate_pending(&pending).await?;
                Ok((pending, token))
            },
        )
    }
    /// Generate/install a selected native authenticator key after recent verification.
    /// The secret result is intended for an authorized enrollment renderer only.
    pub fn reset_authenticator<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RecentSelfGrant,
    ) -> Effect<AuthenticatorKey, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserAuthenticatorKeyManager,
    {
        self.invoke_non_password_once(storage, grant, |native, grant, authority, _| async move {
            let user =
                revalidate_recent_manager_user(&authority, native.user_manager(), &grant).await?;
            let id = user.id();
            acknowledged(native.user_manager().reset_authenticator_key(user).await)?;
            let current = native
                .user_manager()
                .find_by_id(&id)
                .await
                .map_err(IdentityError::Native)?
                .ok_or(IdentityError::Unauthorized)?;
            let key = native
                .user_manager()
                .generate_new_authenticator_key()
                .map_err(IdentityError::Native)?;
            acknowledged(
                native
                    .user_manager()
                    .set_authenticator_key(&current, key)
                    .await,
            )?;
            native
                .user_manager()
                .get_authenticator_key(&current)
                .await
                .map_err(IdentityError::Native)?
                .ok_or(IdentityError::Configuration(
                    "native reset did not install an authenticator key",
                ))
        })
    }
    /// Disable MFA after recent self proof. Enabling requires a verified factor
    /// completion workflow rather than trusting an HTTP boolean.
    pub fn disable_two_factor<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RecentSelfGrant,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserTwoFactorManager,
    {
        self.invoke_non_password_once(storage, grant, |native, grant, authority, _| async move {
            let user =
                revalidate_recent_manager_user(&authority, native.user_manager(), &grant).await?;
            acknowledged(
                native
                    .user_manager()
                    .set_two_factor_enabled(&user, false)
                    .await,
            )
        })
    }
    /// Verify possession of the current persisted key through the selected native
    /// factor provider before enabling MFA. A caller boolean cannot enable it.
    pub fn enable_authenticator<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RecentSelfGrant,
        code: String,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserAuthenticatorKeyManager + UserTwoFactorManager,
        P: AuthenticatorSelection,
        P::Provider:
            for<'a> UserTokenProvider<identity_rs::identity::tokens::AuthenticatorTokenContext<'a>>,
    {
        self.invoke_non_password_once(
            storage,
            (grant, code),
            |native, (grant, code), authority, policies| async move {
                let user =
                    revalidate_recent_manager_user(&authority, native.user_manager(), &grant)
                        .await?;
                let key = native
                    .user_manager()
                    .get_authenticator_key(&user)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Unauthorized)?;
                let context =
                    identity_rs::identity::tokens::AuthenticatorTokenContext::new(&user, &key);
                if !policies
                    .authenticator_provider()?
                    .validate(
                        identity_rs::identity::tokens::Purpose::TWO_FACTOR,
                        &code,
                        &context,
                    )
                    .await
                    .map_err(IdentityError::Token)?
                {
                    return Err(IdentityError::Unauthorized);
                }
                acknowledged(
                    native
                        .user_manager()
                        .set_two_factor_enabled(&user, true)
                        .await,
                )
            },
        )
    }
    /// Replace recovery hashes through the native bounded generator/store and return
    /// plaintext only after its acknowledgment to an authorized enrollment renderer.
    pub fn regenerate_recovery_codes<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RecentSelfGrant,
        count: NonZeroUsize,
    ) -> Effect<Vec<RecoveryCode>, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserTwoFactorRecoveryCodeManager,
    {
        self.invoke_non_password_once(
            storage,
            (grant, count),
            |native, (grant, count), authority, _| async move {
                let user =
                    revalidate_recent_manager_user(&authority, native.user_manager(), &grant)
                        .await?;
                native
                    .user_manager()
                    .generate_new_two_factor_recovery_codes(&user, count.get())
                    .await
                    .map_err(IdentityError::Native)
            },
        )
    }
    /// Select trusted RP/origin/UV settings, then store a native expiring registration
    /// challenge bound to recent self proof. The original options are Arc-retained.
    pub fn begin_passkey_enrollment<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RecentSelfGrant,
        origin: Option<String>,
    ) -> Effect<(EnrollmentGrant, Arc<PublicKeyCredentialCreationOptions>), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserPasskeyChallengeManager,
        P: PasskeySelection,
        P::Policy: PasskeyPolicy,
    {
        self.invoke_non_password_once(
            storage,
            (grant, origin),
            |native, (grant, origin), authority, policies| async move {
                let user =
                    revalidate_recent_manager_user(&authority, native.user_manager(), &grant)
                        .await?;
                let request = policies
                    .passkey_policy()?
                    .resolve(origin.as_deref())
                    .map_err(|_| IdentityError::Policy(http::StatusCode::FORBIDDEN))?;
                request
                    .validate()
                    .map_err(|_| IdentityError::Configuration("selected passkey settings"))?;
                let options = Arc::new(
                    native
                        .user_manager()
                        .generate_passkey_registration_options(&user, &request)
                        .await
                        .map_err(IdentityError::Native)?,
                );
                let grant = crate::authority::EnrollmentGrant::new(grant, options.clone());
                Ok((grant, options))
            },
        )
    }
    /// Revalidate recent owner/ceremony binding, then let native policy validation
    /// consume the one-use challenge and verify attestation before persistence.
    pub fn enroll_passkey<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        input: PasskeyEnrollment,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserPasskeyChallengeManager,
        P: PasskeySelection,
        P::Policy: PasskeyPolicy,
    {
        self.invoke_non_password_once(
            storage,
            input,
            |native, input, authority, policies| async move {
                let user = revalidate_recent_manager_user(
                    &authority,
                    native.user_manager(),
                    input.grant.recent(),
                )
                .await?;
                let client = CollectedClientData::parse(input.response.client_data_json())
                    .map_err(|_| IdentityError::Unauthorized)?;
                if client.challenge() != input.grant.options.challenge().as_bytes() {
                    return Err(IdentityError::Unauthorized);
                }
                acknowledged(
                    native
                        .user_manager()
                        .add_passkey_from_registration_challenge(
                            &user,
                            &input.response,
                            policies.passkey_policy()?,
                            input.name,
                        )
                        .await,
                )
            },
        )
    }
    /// Begin a native discoverable assertion ceremony using retained trusted policy.
    pub fn passkey_login_options<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        origin: Option<String>,
    ) -> Effect<PublicKeyCredentialRequestOptions, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserPasskeyChallengeManager,
        P: PasskeySelection,
        P::Policy: PasskeyPolicy,
    {
        self.invoke_non_password_once(storage, origin, |native, origin, _, policies| async move {
            let request = policies
                .passkey_policy()?
                .resolve(origin.as_deref())
                .map_err(|_| IdentityError::Policy(http::StatusCode::FORBIDDEN))?;
            request
                .validate()
                .map_err(|_| IdentityError::Configuration("selected passkey settings"))?;
            native
                .user_manager()
                .generate_passkey_assertion_options(None, &request)
                .await
                .map_err(IdentityError::Native)
        })
    }
    /// Complete native one-use assertion/counter handling and admission before grants.
    pub fn passkey_login<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        response: PasskeyAssertionResponse,
    ) -> Effect<LoginOutcome, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: PasskeySignInManager,
        P: PasskeySelection,
        P::Policy: PasskeyPolicy,
    {
        self.invoke_non_password_once(
            storage,
            response,
            |native, response, authority, policies| async move {
                let session = native
                    .passkey_sign_in(&response, policies.passkey_policy()?)
                    .await
                    .map_err(IdentityError::Native)?;
                complete_login(&authority, session).await
            },
        )
    }
    /// Remove an owned credential only after recent verification; native atomic
    /// ownership/security invalidation governs the acknowledged result.
    pub fn remove_passkey<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RecentSelfGrant,
        id: PasskeyCredentialId,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserPasskeyManager,
    {
        self.invoke_non_password_once(
            storage,
            (grant, id),
            |native, (grant, id), authority, _| async move {
                let user =
                    revalidate_recent_manager_user(&authority, native.user_manager(), &grant)
                        .await?;
                acknowledged(native.user_manager().remove_passkey(&user, &id).await)
            },
        )
    }
    /// Verify application-owned external protocol evidence using the retained D18
    /// verifier. Unknown/invalid evidence yields no private external receipt.
    pub fn verify_external<I, E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        evidence: I,
    ) -> Effect<Option<VerifiedExternalGrant>, E, R>
    where
        I: Send + Sync + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        P: ExternalSelection,
        P::Verifier: identity_rs::identity::external::ExternalIdentityVerifier<I>,
    {
        self.invoke_scoped_once(
            storage,
            evidence,
            |evidence, authority, policies| async move {
                authority
                    .external(&evidence, policies.external_verifier()?)
                    .await
            },
        )
    }
    /// Apply current native external admission/MFA policy to trusted evidence.
    /// External token persistence happens only on an actual completed outcome.
    pub fn external_login<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: VerifiedExternalGrant,
        persistent: bool,
    ) -> Effect<LoginOutcome, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: ExternalLoginSignInManager,
    {
        self.invoke_non_password_once(
            storage,
            (grant, persistent),
            |native, (grant, persistent), authority, _| async move {
                authority.validate_external(&grant)?;
                let session = native
                    .external_login_sign_in_session(&grant.evidence, persistent)
                    .await
                    .map_err(IdentityError::Native)?;
                if session.completed().is_some() {
                    acknowledged(
                        native
                            .update_external_authentication_tokens(grant.evidence.info())
                            .await,
                    )?;
                }
                let mut outcome = complete_login(&authority, session).await?;
                if let LoginOutcome::Pending(pending) = &mut outcome {
                    pending.external = Some(grant);
                }
                Ok(outcome)
            },
        )
    }
    /// Link a provider association only after recent self and trusted external
    /// verification; the native store enforces unique provider/key ownership.
    pub fn link_external<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        recent: RecentSelfGrant,
        external: VerifiedExternalGrant,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserLoginManager,
    {
        self.invoke_non_password_once(
            storage,
            (recent, external),
            |native, (recent, external), authority, _| async move {
                let user =
                    revalidate_recent_manager_user(&authority, native.user_manager(), &recent)
                        .await?;
                authority.validate_external(&external)?;
                acknowledged(
                    native
                        .user_manager()
                        .add_login(&user, external.evidence.info().user_login_info())
                        .await,
                )
            },
        )
    }
    /// Remove an owned association with recent proof and native security invalidation.
    pub fn unlink_external<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RecentSelfGrant,
        provider: LoginProvider,
        key: ProviderKey,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserLoginManager,
    {
        self.invoke_non_password_once(
            storage,
            (grant, provider, key),
            |native, (grant, provider, key), authority, _| async move {
                let user =
                    revalidate_recent_manager_user(&authority, native.user_manager(), &grant)
                        .await?;
                acknowledged(
                    native
                        .user_manager()
                        .remove_login(&user, &provider, &key)
                        .await,
                )
            },
        )
    }
    /// Generate native email-confirmation evidence for current authorized self state.
    pub fn email_confirmation_token<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: SelfGrant,
    ) -> Effect<String, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserEmailManager,
        P: EmailSelection,
        P::Provider: UserTokenProvider<IdentityUser>,
    {
        self.invoke_non_password_once(
            storage,
            grant,
            |native, grant, authority, policies| async move {
                let user =
                    revalidate_manager_user(&authority, native.user_manager(), &grant).await?;
                native
                    .user_manager()
                    .generate_email_confirmation_token(&user, policies.email_provider()?)
                    .await
                    .map_err(IdentityError::Native)
            },
        )
    }
    /// Confirm the native purpose-bound token; lookup identity alone grants nothing.
    pub fn confirm_email<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        id: UserId,
        token: String,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserEmailManager,
        P: EmailSelection,
        P::Provider: UserTokenProvider<IdentityUser>,
    {
        self.invoke_non_password_once(
            storage,
            (id, token),
            |native, (id, token), _, policies| async move {
                let user = native
                    .user_manager()
                    .find_by_id(&id)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Unauthorized)?;
                native
                    .user_manager()
                    .confirm_email(user, policies.email_provider()?, &token)
                    .await
                    .map(|_| ())
                    .map_err(IdentityError::Native)
            },
        )
    }
    /// Change an unconfirmed contact through native normalization/uniqueness after
    /// recent verification; callers cannot claim confirmation by supplying a flag.
    pub fn set_email<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RecentSelfGrant,
        email: Option<EmailAddress>,
    ) -> Effect<AccountView, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserEmailManager,
    {
        self.invoke_non_password_once(
            storage,
            (grant, email),
            |native, (grant, email), authority, _| async move {
                let user =
                    revalidate_recent_manager_user(&authority, native.user_manager(), &grant)
                        .await?;
                let user = native
                    .user_manager()
                    .set_email(user, email.as_ref().map(EmailAddress::as_str))
                    .await
                    .map_err(IdentityError::Native)?;
                Ok(AccountView::from_user(&user))
            },
        )
    }
    /// Change an unconfirmed phone contact using the selected native manager.
    pub fn set_phone_number<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RecentSelfGrant,
        phone: Option<PhoneNumber>,
    ) -> Effect<AccountView, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserPhoneNumberManager,
    {
        self.invoke_non_password_once(
            storage,
            (grant, phone),
            |native, (grant, phone), authority, _| async move {
                let user =
                    revalidate_recent_manager_user(&authority, native.user_manager(), &grant)
                        .await?;
                let user = native
                    .user_manager()
                    .set_phone_number(user, phone.as_ref().map(PhoneNumber::as_str))
                    .await
                    .map_err(IdentityError::Native)?;
                Ok(AccountView::from_user(&user))
            },
        )
    }
    /// Read one finite native page, then revalidate scope and per-account application
    /// policy for each emitted view. No database transaction spans client rendering.
    pub fn accounts_page<E, R, F, Fut, D, DFut>(
        &self,
        storage: &EffectConstruction<R, E>,
        scope: ScopeGrant,
        after: Option<UserId>,
        limit: NonZeroU16,
        decide: D,
        allow: F,
    ) -> Effect<AccountViewPage, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserQueryableManager,
        D: Fn(UserId, Arc<str>, Arc<str>) -> DFut + Send + Sync + 'static,
        DFut: Future<Output = Result<PermissionDecision, IdentityError>> + Send + 'static,
        F: Fn(UserId, UserId) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<bool, IdentityError>> + Send + 'static,
    {
        self.invoke_non_password_once(
            storage,
            (scope, after, limit, decide, allow),
            |native, (scope, after, limit, decide, allow), authority, _| async move {
                if scope.target() != &PermissionTarget::Accounts
                    || scope.operation() != &PermissionOperation::AccountsRead
                {
                    return Err(IdentityError::Unauthorized);
                }
                authority
                    .revalidate_scope(&scope, |actor, action, resource| {
                        decide(actor, action, resource)
                    })
                    .await?;
                let page = native
                    .user_manager()
                    .users_page(after, limit)
                    .await
                    .map_err(IdentityError::Native)?;
                let next = page.next();
                let mut accounts = Vec::new();
                for user in page.into_users() {
                    let actor = authority
                        .revalidate_scope(&scope, |actor, action, resource| {
                            decide(actor, action, resource)
                        })
                        .await?;
                    if allow(actor.id(), user.id()).await? {
                        accounts.push(AccountView::from_user(&user));
                    }
                }
                Ok(AccountViewPage { accounts, next })
            },
        )
    }
    /// Revalidate exact action/resource/revision permission before a selected
    /// administrative account callback. The callback receives current target state;
    /// native mutation interfaces retain their actual acknowledgment boundaries.
    #[expect(
        clippy::too_many_arguments,
        reason = "explicit regional EffectConstruction storage parameter alongside administrative workflow inputs"
    )]
    pub fn administer_account<I, A, E, R, D, DFut, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: PermissionGrant,
        action: AccountAction,
        target: UserId,
        input: I,
        decide: D,
        operation: F,
    ) -> Effect<A, E, R>
    where
        I: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserLifecycleManager,
        D: Fn(UserId, Arc<str>, Arc<str>) -> DFut + Send + Sync + 'static,
        DFut: Future<Output = Result<PermissionDecision, IdentityError>> + Send + 'static,
        F: Fn(C::Native, IdentityUser, I) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        let AccountAction {
            operation: operation_kind,
            action,
            resource,
        } = action;
        self.invoke_once(
            storage,
            (
                grant,
                operation_kind,
                action,
                resource,
                target,
                input,
                decide,
                operation,
            ),
            |native,
             (grant, operation_kind, action, resource, target, input, decide, operation),
             authority,
             _| async move {
                if grant.target() != &PermissionTarget::Account(target)
                    || grant.operation() != &operation_kind
                {
                    return Err(IdentityError::Unauthorized);
                }
                authority
                    .revalidate_permission(&grant, &action, &resource, |actor, action, resource| {
                        decide(actor, action, resource)
                    })
                    .await?;
                let user = native
                    .user_manager()
                    .find_by_id(&target)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Unauthorized)?;
                operation(native, user, input).await
            },
        )
    }
    /// Revalidate approved role permission and current native role revision before
    /// a selected role-manager callback; role services are actual configured components.
    pub fn administer_role<I, A, E, R, D, DFut, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RoleGrant,
        operation_kind: PermissionOperation,
        input: I,
        decide: D,
        operation: F,
    ) -> Effect<A, E, R>
    where
        I: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        D: Fn(UserId, Arc<str>, Arc<str>) -> DFut + Send + Sync + 'static,
        DFut: Future<Output = Result<PermissionDecision, IdentityError>> + Send + 'static,
        F: Fn(C::Native, IdentityRole, I) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        self.invoke_non_password_once(
            storage,
            (grant, operation_kind, input, decide, operation),
            |native, (grant, operation_kind, input, decide, operation), authority, _| async move {
                let role = authority
                    .revalidate_role(&grant, &operation_kind, |actor, action, resource| {
                        decide(actor, action, resource)
                    })
                    .await?;
                operation(native, role, input).await
            },
        )
    }
    /// Internal non-password administrative account helper for workflows that never hash/verify passwords.
    #[expect(
        clippy::too_many_arguments,
        reason = "explicit regional EffectConstruction storage parameter alongside administrative workflow inputs"
    )]
    fn administer_account_non_password<I, A, E, R, D, DFut, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: PermissionGrant,
        action: AccountAction,
        target: UserId,
        input: I,
        decide: D,
        operation: F,
    ) -> Effect<A, E, R>
    where
        I: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserLifecycleManager,
        D: Fn(UserId, Arc<str>, Arc<str>) -> DFut + Send + Sync + 'static,
        DFut: Future<Output = Result<PermissionDecision, IdentityError>> + Send + 'static,
        F: Fn(C::Native, IdentityUser, I) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        let AccountAction {
            operation: operation_kind,
            action,
            resource,
        } = action;
        self.invoke_non_password_once(
            storage,
            (
                grant,
                operation_kind,
                action,
                resource,
                target,
                input,
                decide,
                operation,
            ),
            |native,
             (grant, operation_kind, action, resource, target, input, decide, operation),
             authority,
             _| async move {
                if grant.target() != &PermissionTarget::Account(target)
                    || grant.operation() != &operation_kind
                {
                    return Err(IdentityError::Unauthorized);
                }
                authority
                    .revalidate_permission(&grant, &action, &resource, |actor, action, resource| {
                        decide(actor, action, resource)
                    })
                    .await?;
                let user = native
                    .user_manager()
                    .find_by_id(&target)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Unauthorized)?;
                operation(native, user, input).await
            },
        )
    }
    /// Create a role through selected native validation/normalization only after
    /// exact application action/resource/revision permission revalidation.
    pub fn create_role<E, R, D, DFut>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: PermissionGrant,
        action: Arc<str>,
        resource: Arc<str>,
        name: UserName,
        decide: D,
    ) -> Effect<RoleView, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: RoleLifecycleManager,
        D: Fn(UserId, Arc<str>, Arc<str>) -> DFut + Send + Sync + 'static,
        DFut: Future<Output = Result<PermissionDecision, IdentityError>> + Send + 'static,
    {
        self.invoke_non_password_once(
            storage,
            (grant, action, resource, name, decide),
            |native, (grant, action, resource, name, decide), authority, _| async move {
                if grant.target() != &PermissionTarget::Roles
                    || grant.operation() != &PermissionOperation::RoleCreate
                {
                    return Err(IdentityError::Unauthorized);
                }
                authority
                    .revalidate_permission(&grant, &action, &resource, |actor, action, resource| {
                        decide(actor, action, resource)
                    })
                    .await?;
                let role = native.create(name).await.map_err(IdentityError::Native)?;
                Ok(RoleView::from_role(&role))
            },
        )
    }
    /// Rename the current revision-bound role and preserve its stable ID.
    pub fn rename_role<E, R, D, DFut>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RoleGrant,
        name: UserName,
        decide: D,
    ) -> Effect<RoleView, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: RoleLifecycleManager,
        D: Fn(UserId, Arc<str>, Arc<str>) -> DFut + Send + Sync + 'static,
        DFut: Future<Output = Result<PermissionDecision, IdentityError>> + Send + 'static,
    {
        self.administer_role(
            storage,
            grant,
            PermissionOperation::RoleRename,
            name,
            decide,
            |native, role, name| async move {
                // Native RoleLifecycleManager::update recomputes equality through its
                // selected normalizer; this owned accessor conversion retains a valid
                // temporary aggregate without manufacturing a new role identity.
                let normalized =
                    role.normalized_name()
                        .cloned()
                        .ok_or(IdentityError::Configuration(
                            "stored named role has no normalized key",
                        ))?;
                let role = native
                    .update(role.with_name_and_normalized_name(name, normalized))
                    .await
                    .map_err(IdentityError::Native)?;
                Ok(RoleView::from_role(&role))
            },
        )
    }
    /// Delete only the freshly authorized stable role; native deletion owns its
    /// actual membership/claims acknowledgment boundary.
    pub fn delete_role<E, R, D, DFut>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RoleGrant,
        decide: D,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: RoleLifecycleManager,
        D: Fn(UserId, Arc<str>, Arc<str>) -> DFut + Send + Sync + 'static,
        DFut: Future<Output = Result<PermissionDecision, IdentityError>> + Send + 'static,
    {
        self.administer_role(
            storage,
            grant,
            PermissionOperation::RoleDelete,
            (),
            decide,
            |native, role, ()| async move { acknowledged(native.delete(&role).await) },
        )
    }
    /// Persist one native role claim only after current role/permission checks.
    pub fn add_role_claim<E, R, D, DFut>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RoleGrant,
        claim: IdentityClaim,
        decide: D,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: RoleClaimManager,
        D: Fn(UserId, Arc<str>, Arc<str>) -> DFut + Send + Sync + 'static,
        DFut: Future<Output = Result<PermissionDecision, IdentityError>> + Send + 'static,
    {
        self.administer_role(
            storage,
            grant,
            PermissionOperation::RoleClaimAdd,
            claim,
            decide,
            |native, role, claim| async move { acknowledged(native.add_claim(&role, claim).await) },
        )
    }
    /// Remove exactly the requested native claim from the current authorized role.
    pub fn remove_role_claim<E, R, D, DFut>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RoleGrant,
        claim: IdentityClaim,
        decide: D,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: RoleClaimManager,
        D: Fn(UserId, Arc<str>, Arc<str>) -> DFut + Send + Sync + 'static,
        DFut: Future<Output = Result<PermissionDecision, IdentityError>> + Send + 'static,
    {
        self.administer_role(
            storage,
            grant,
            PermissionOperation::RoleClaimRemove,
            claim,
            decide,
            |native, role, claim| async move {
                acknowledged(native.remove_claim(&role, &claim).await)
            },
        )
    }
    /// Enumerate one finite native role page and revalidate application scope and
    /// per-role visibility before each safe view. No client lifetime owns SQL.
    pub fn roles_page<E, R, D, DFut, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
        scope: ScopeGrant,
        after: Option<RoleId>,
        limit: NonZeroU16,
        decide: D,
        allow: F,
    ) -> Effect<RoleViewPage, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: RoleQueryableManager,
        D: Fn(UserId, Arc<str>, Arc<str>) -> DFut + Send + Sync + 'static,
        DFut: Future<Output = Result<PermissionDecision, IdentityError>> + Send + 'static,
        F: Fn(UserId, RoleId) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<bool, IdentityError>> + Send + 'static,
    {
        self.invoke_non_password_once(
            storage,
            (scope, after, limit, decide, allow),
            |native, (scope, after, limit, decide, allow), authority, _| async move {
                if scope.target() != &PermissionTarget::Roles
                    || scope.operation() != &PermissionOperation::RolesRead
                {
                    return Err(IdentityError::Unauthorized);
                }
                authority
                    .revalidate_scope(&scope, |actor, action, resource| {
                        decide(actor, action, resource)
                    })
                    .await?;
                let page = native
                    .roles_page(after, limit)
                    .await
                    .map_err(IdentityError::Native)?;
                let next = page.next();
                let mut roles = Vec::new();
                for role in page.into_roles() {
                    let actor = authority
                        .revalidate_scope(&scope, |actor, action, resource| {
                            decide(actor, action, resource)
                        })
                        .await?;
                    if allow(actor.id(), role.id()).await? {
                        roles.push(RoleView::from_role(&role));
                    }
                }
                Ok(RoleViewPage { roles, next })
            },
        )
    }
    /// Apply membership to a current target only after exact administrative
    /// permission checks. Native role lookup resolves stable ownership/normalization.
    #[expect(
        clippy::too_many_arguments,
        reason = "explicit regional EffectConstruction storage parameter alongside administrative workflow inputs"
    )]
    pub fn add_account_to_role<E, R, D, DFut>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: PermissionGrant,
        action: Arc<str>,
        resource: Arc<str>,
        target: UserId,
        name: String,
        decide: D,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserRoleManager,
        D: Fn(UserId, Arc<str>, Arc<str>) -> DFut + Send + Sync + 'static,
        DFut: Future<Output = Result<PermissionDecision, IdentityError>> + Send + 'static,
    {
        self.administer_account_non_password(
            storage,
            grant,
            AccountAction {
                operation: PermissionOperation::MembershipAdd,
                action,
                resource,
            },
            target,
            name,
            decide,
            |native, user, name| async move {
                acknowledged(native.user_manager().add_to_role(&user, &name).await)
            },
        )
    }
    /// Remove current target membership under exact administrative permission.
    #[expect(
        clippy::too_many_arguments,
        reason = "explicit regional EffectConstruction storage parameter alongside administrative workflow inputs"
    )]
    pub fn remove_account_from_role<E, R, D, DFut>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: PermissionGrant,
        action: Arc<str>,
        resource: Arc<str>,
        target: UserId,
        name: String,
        decide: D,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserRoleManager,
        D: Fn(UserId, Arc<str>, Arc<str>) -> DFut + Send + Sync + 'static,
        DFut: Future<Output = Result<PermissionDecision, IdentityError>> + Send + 'static,
    {
        self.administer_account_non_password(
            storage,
            grant,
            AccountAction {
                operation: PermissionOperation::MembershipRemove,
                action,
                resource,
            },
            target,
            name,
            decide,
            |native, user, name| async move {
                acknowledged(native.user_manager().remove_from_role(&user, &name).await)
            },
        )
    }
    /// Issue the configured native cookie only from a current completed result.
    /// The original native session/ticket is retained and no arbitrary ticket is accepted.
    pub fn sign_in_cookie<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        outcome: LoginOutcome,
    ) -> Effect<http::HeaderValue, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserLifecycleManager,
        P: TicketSelection + PrincipalSelection,
        P::Service: CookieSessionService + SessionIssuance,
        P::Principal: PrincipalComponents<Users<C::Native>>,
    {
        self.invoke_non_password_once(
            storage,
            outcome,
            |native, outcome, authority, policies| async move {
                let LoginOutcome::Completed { session, actor, .. } = outcome else {
                    return Err(IdentityError::Unauthorized);
                };
                let user =
                    revalidate_manager_user(&authority, native.user_manager(), &actor).await?;
                let service = policies.ticket_service()?;
                let original = session.ticket().ok_or(IdentityError::Unauthorized)?;
                let ticket = session_ticket(
                    authority.backend(),
                    native.user_manager(),
                    &user,
                    original,
                    policies.principal_policy()?,
                    service,
                    authority.clock(),
                )
                .await?;
                authority.revalidate(&actor).await?;
                service
                    .sign_in_cookie(&ticket)
                    .await
                    .map_err(IdentityError::Ticket)
            },
        )
    }
    /// Authenticate native-cookie mode using native format, explicit expiry,
    /// unconditional native current-stamp validation and selected claim mapping.
    /// Arbitrary `AuthenticatedIdentity` request extensions are never consulted.
    pub fn authenticate_cookie<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        headers: http::HeaderMap,
    ) -> Effect<CookieAuthentication, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>:
            identity_rs::identity::principal::security_stamp::SecurityStampUserAccessor,
        P: TicketSelection + PrincipalSelection,
        P::Service: CookieSessionService,
        P::Principal: PrincipalComponents<Users<C::Native>>,
    {
        self.invoke_non_password_once(
            storage,
            headers,
            |native, headers, authority, policies| async move {
                match verify_cookie_headers(&native, &headers, &authority, policies.as_ref())
                    .await?
                {
                    VerifiedCookie::Missing => Ok(CookieAuthentication::Missing),
                    VerifiedCookie::Rejected { removal } => {
                        Ok(CookieAuthentication::Rejected { removal })
                    }
                    VerifiedCookie::Authenticated {
                        ticket,
                        actor,
                        renewal,
                        ..
                    } => Ok(CookieAuthentication::Authenticated {
                        ticket,
                        actor,
                        renewal,
                    }),
                }
            },
        )
    }

    /// Authenticate request-owned cookie headers once, installing grant, cached user,
    /// and any native renewal/removal `Set-Cookie` header directly on the request.
    fn authenticate_cookie_request<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        request: effect_server::Request,
        admission: Option<PreparedNonPasswordInvocation<S::Backend>>,
    ) -> Effect<bool, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>:
            identity_rs::identity::principal::security_stamp::SecurityStampUserAccessor,
        P: TicketSelection + PrincipalSelection,
        P::Service: CookieSessionService,
        P::Principal: PrincipalComponents<Users<C::Native>>,
    {
        if let Some(admission) = admission {
            self.invoke_non_password_prepared_once(
                storage,
                admission,
                request,
                run_authenticate_cookie_request::<S::Backend, C::Native, P>,
            )
        } else {
            self.invoke_non_password_once(
                storage,
                request,
                run_authenticate_cookie_request::<S::Backend, C::Native, P>,
            )
        }
    }
    /// Issue bearer mode only from trusted completion and exact current user state.
    /// Persist the native refresh digest before returning any secret credentials.
    pub fn sign_in_bearer<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        outcome: LoginOutcome,
    ) -> Effect<IssuedBearer, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserAuthenticationTokenManager,
        P: TokenSelection,
        P::Provider: UserTokenProvider<IdentityUser> + BearerIssuance,
    {
        self.invoke_non_password_once(
            storage,
            outcome,
            |native, outcome, authority, policies| async move {
                let LoginOutcome::Completed { actor, .. } = outcome else {
                    return Err(IdentityError::Unauthorized);
                };
                let user =
                    revalidate_manager_user(&authority, native.user_manager(), &actor).await?;
                let provider = policies.token_provider()?;
                let tokens = identity_rs::identity::tokens::issue_bearer_tokens(provider, &user)
                    .await
                    .map_err(IdentityError::Bearer)?;
                let hash =
                    identity_rs::identity::tokens::refresh_token_hash(tokens.refresh_token())
                        .map_err(IdentityError::Bearer)?;
                authority.revalidate(&actor).await?;
                acknowledged(
                    native
                        .user_manager()
                        .set_authentication_token(
                            &user,
                            identity_rs::identity::tokens::bearer_login_provider(),
                            identity_rs::identity::tokens::refresh_token_name(),
                            Some(hash),
                        )
                        .await,
                )?;
                Ok(IssuedBearer {
                    tokens,
                    lifetime: provider.access_lifetime_seconds(),
                })
            },
        )
    }
    /// Verify native refresh evidence and atomically rotate exactly its current
    /// stored digest before returning replacements. Refresh never yields recent proof.
    pub fn refresh_bearer<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        token: String,
    ) -> Effect<(IssuedBearer, SelfGrant), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserAuthenticationTokenManager + UserManagerConfiguration,
        P: TokenSelection,
        P::Provider: UserTokenProvider<IdentityUser> + BearerIssuance,
    {
        self.invoke_non_password_once(
            storage,
            token,
            |native, token, authority, policies| async move {
                let provider = policies.token_provider()?;
                let epoch_before = authority.current_user_epoch();
                let (completed, expected) =
                    identity_rs::identity::CompletedAuthentication::verify_refresh(
                        native.user_manager(),
                        provider,
                        &token,
                    )
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Unauthorized)?;
                let actor = authority
                    .bind_verified_user(completed.user(), epoch_before)
                    .await?;
                let tokens =
                    identity_rs::identity::tokens::issue_bearer_tokens(provider, completed.user())
                        .await
                        .map_err(IdentityError::Bearer)?;
                let replacement =
                    identity_rs::identity::tokens::refresh_token_hash(tokens.refresh_token())
                        .map_err(IdentityError::Bearer)?;
                authority.revalidate(&actor).await?;
                if !native
                    .user_manager()
                    .replace_authentication_token_if_matches(
                        completed.user(),
                        &identity_rs::identity::tokens::bearer_login_provider(),
                        &identity_rs::identity::tokens::refresh_token_name(),
                        &expected,
                        replacement,
                    )
                    .await
                    .map_err(IdentityError::Native)?
                {
                    return Err(IdentityError::Unauthorized);
                }
                Ok((
                    IssuedBearer {
                        tokens,
                        lifetime: provider.access_lifetime_seconds(),
                    },
                    actor,
                ))
            },
        )
    }
    /// Acknowledge bearer refresh revocation for current self; no browser cookie
    /// or CSRF behavior is invented for bearer-only mode.
    pub fn logout_bearer<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: SelfGrant,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserAuthenticationTokenManager,
    {
        self.invoke_non_password_once(storage, grant, |native, grant, authority, _| async move {
            let user = revalidate_manager_user(&authority, native.user_manager(), &grant).await?;
            acknowledged(
                native
                    .user_manager()
                    .remove_authentication_token(
                        &user,
                        &identity_rs::identity::tokens::bearer_login_provider(),
                        &identity_rs::identity::tokens::refresh_token_name(),
                    )
                    .await,
            )
        })
    }
    /// Persist selected stored mode only after native completion and selected
    /// principal/UTC session policy. The receipt is acknowledged storage state.
    pub fn store_session<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        outcome: LoginOutcome,
        id: uuid::Uuid,
    ) -> Effect<uuid::Uuid, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserLifecycleManager,
        S: SessionSelection,
        P: TicketSelection + PrincipalSelection,
        P::Service: SessionIssuance,
        P::Principal: PrincipalComponents<Users<C::Native>>,
    {
        let bundle = self.retained_storage();
        self.invoke_non_password_once(
            storage,
            (bundle, outcome, id),
            |native, (bundle, outcome, id), authority, policies| async move {
                let LoginOutcome::Completed { session, actor, .. } = outcome else {
                    return Err(IdentityError::Unauthorized);
                };
                let user =
                    revalidate_manager_user(&authority, native.user_manager(), &actor).await?;
                let ticket = session_ticket(
                    authority.backend(),
                    native.user_manager(),
                    &user,
                    session.ticket().ok_or(IdentityError::Unauthorized)?,
                    policies.principal_policy()?,
                    policies.ticket_service()?,
                    authority.clock(),
                )
                .await?;
                authority.revalidate(&actor).await?;
                bundle
                    .sessions_store()?
                    .store(
                        user.id(),
                        id,
                        ticket
                            .properties()
                            .expires_utc()
                            .ok_or(IdentityError::Configuration("stored session expiry"))?,
                        &ticket,
                    )
                    .await
            },
        )
    }
    /// Authenticate actual stored mode by native protected-ticket verification and
    /// current native stamp checks. A stored record alone cannot mint authority.
    pub fn authenticate_stored_session<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        owner: UserId,
        id: uuid::Uuid,
    ) -> Effect<Option<SelfGrant>, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>:
            identity_rs::identity::principal::security_stamp::SecurityStampUserAccessor,
        S: SessionSelection,
        P: PrincipalSelection,
        P::Principal: PrincipalComponents<Users<C::Native>>,
    {
        let bundle = self.retained_storage();
        self.invoke_non_password_once(
            storage,
            (bundle, owner, id),
            |native, (bundle, owner, id), authority, policies| async move {
                use identity_rs::identity::principal::security_stamp::SecurityStampUserAccessor;
                use identity_rs::identity::ticket::{
                    AuthenticationTicketValidator, TicketValidationOutcome,
                };
                let Some(ticket) = bundle
                    .sessions_store()?
                    .load(owner, id, authority.clock().now())
                    .await?
                else {
                    return Ok(None);
                };
                let principal = policies.principal_policy()?;
                let validator = CurrentTicketValidator::new(
                    authority.backend(),
                    native.user_manager(),
                    principal,
                    authority.clock(),
                );
                let epoch_before = authority.current_user_epoch();
                let ticket = match validator
                    .validate_ticket(ticket)
                    .await
                    .map_err(IdentityError::Ticket)?
                {
                    TicketValidationOutcome::Accepted(ticket)
                    | TicketValidationOutcome::Renewed(ticket) => ticket,
                    TicketValidationOutcome::Rejected => return Ok(None),
                };
                let user = if let Some(user) = validator.take_verified() {
                    user
                } else {
                    let Some(user) = native
                        .user_manager()
                        .find_user_by_principal(ticket.principal(), principal.claims_options())
                        .await
                        .map_err(IdentityError::Native)?
                    else {
                        return Ok(None);
                    };
                    user
                };
                if user.id() != owner {
                    return Err(IdentityError::Unauthorized);
                }
                authority
                    .bind_verified_user(&user, epoch_before)
                    .await
                    .map(Some)
            },
        )
    }
    /// Revoke exactly an owned stored revision and await acknowledgment before logout.
    pub fn revoke_session<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: SelfGrant,
        id: uuid::Uuid,
        expected: uuid::Uuid,
    ) -> Effect<bool, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        S: SessionSelection,
    {
        let bundle = self.retained_storage();
        self.invoke_scoped_once(
            storage,
            (bundle, grant, id, expected),
            |(bundle, grant, id, expected), authority, _| async move {
                let user = authority.revalidate(&grant).await?;
                bundle
                    .sessions_store()?
                    .revoke(user.id(), id, expected)
                    .await
            },
        )
    }
    /// Read selected consent/preferences after current self verification, then
    /// recheck authority immediately before emitting the application-owned document.
    pub fn preferences<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: SelfGrant,
        key: uuid::Uuid,
    ) -> Effect<Option<VersionedDocument<<S::Consent as ConsentStore>::Document>>, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        S: ConsentSelection,
    {
        let bundle = self.retained_storage();
        self.invoke_scoped_once(
            storage,
            (bundle, grant, key),
            |(bundle, grant, key), authority, _| async move {
                let user = authority.revalidate(&grant).await?;
                let value = bundle
                    .consent_store()?
                    .read(user.id(), key, authority.clock().now())
                    .await?;
                authority.revalidate(&grant).await?;
                Ok(value)
            },
        )
    }
    /// Persist one selected consent/preferences representation under exact self
    /// ownership and optional expected revision; no default preference is invented.
    pub fn update_preferences<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: SelfGrant,
        key: uuid::Uuid,
        expected: Option<uuid::Uuid>,
        expires_at: Option<time::OffsetDateTime>,
        document: <S::Consent as ConsentStore>::Document,
    ) -> Effect<uuid::Uuid, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        S: ConsentSelection,
    {
        let bundle = self.retained_storage();
        self.invoke_scoped_once(
            storage,
            (bundle, grant, key, expected, expires_at, document),
            |(bundle, grant, key, expected, expires_at, document), authority, _| async move {
                let user = authority.revalidate(&grant).await?;
                bundle
                    .consent_store()?
                    .write(user.id(), key, expected, expires_at, document)
                    .await
            },
        )
    }
    /// Obtain this owner's selected complete security aggregate for trusted
    /// application workflows. It has no automatic HTTP serialization/view policy.
    pub fn account_snapshot<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: SelfGrant,
    ) -> Effect<AccountSnapshot<S::Accounts>, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        S: AccountSelection,
    {
        self.invoke_scoped_capability_once(
            storage,
            grant,
            |bundle, grant, authority, _| async move {
                let user = authority.revalidate(&grant).await?;
                let snapshot = bundle.accounts_store()?.load(user.id()).await?;
                if let Some(value) = &snapshot {
                    let metadata = value.snapshot.metadata();
                    if metadata.id() != user.id()
                        || metadata.concurrency_stamp() != user.concurrency_stamp()
                        || metadata.security_stamp() != user.security_stamp()
                    {
                        return Err(IdentityError::StaleGrant);
                    }
                }
                authority.revalidate(&grant).await?;
                Ok(snapshot)
            },
        )
    }
    /// Apply an application-owned native aggregate transform to the current
    /// recent-authorized owner and replace exactly its aggregate revision.
    /// The transform must retain selected native validation/crypto components;
    /// this API never treats a deserialized HTTP aggregate as credential proof.
    pub fn mutate_account_snapshot<I, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RecentSelfGrant,
        input: I,
        transform: F,
    ) -> Effect<<S::Accounts as AccountSnapshots>::Revision, E, R>
    where
        I: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        S: AccountSelection,
        F: Fn(C::Native, <S::Accounts as AccountSnapshots>::Snapshot, I) -> Fut
            + Send
            + Sync
            + 'static,
        Fut: Future<Output = Result<<S::Accounts as AccountSnapshots>::Snapshot, IdentityError>>
            + Send
            + 'static,
    {
        self.invoke_capability_once(
            storage,
            (grant, input, transform),
            |bundle, native, (grant, input, transform), authority, _| async move {
                let user = authority.revalidate_recent(&grant).await?;
                let value = bundle
                    .accounts_store()?
                    .load(user.id())
                    .await?
                    .ok_or(IdentityError::Unauthorized)?;
                if value.snapshot.metadata().id() != user.id()
                    || value.snapshot.metadata().security_stamp() != user.security_stamp()
                    || value.snapshot.metadata().concurrency_stamp() != user.concurrency_stamp()
                {
                    return Err(IdentityError::StaleGrant);
                }
                let snapshot = transform(native, value.snapshot, input).await?;
                if snapshot.metadata().id() != user.id() {
                    return Err(IdentityError::Unauthorized);
                }
                authority.revalidate_recent(&grant).await?;
                bundle
                    .accounts_store()?
                    .replace(value.revision, snapshot)
                    .await
            },
        )
    }
    /// Delete the selected complete self aggregate only at its exact current
    /// revision after recent proof; this is one acknowledged aggregate transaction.
    pub fn delete_account<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RecentSelfGrant,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        S: AccountSelection,
    {
        self.invoke_scoped_capability_once(
            storage,
            grant,
            |bundle, grant, authority, _| async move {
                let user = authority.revalidate_recent(&grant).await?;
                let value = bundle
                    .accounts_store()?
                    .load(user.id())
                    .await?
                    .ok_or(IdentityError::Unauthorized)?;
                authority.revalidate_recent(&grant).await?;
                bundle
                    .accounts_store()?
                    .delete(user.id(), value.revision)
                    .await
            },
        )
    }
    /// Acknowledge selected durable delivery acceptance before handing the
    /// original request to its application-owned transport callback. Callback
    /// failure does not undo acceptance and no automatic retry is performed.
    pub fn deliver<A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: SelfGrant,
        id: uuid::Uuid,
        expires_at: Option<time::OffsetDateTime>,
        request: <S::Delivery as DurableRequests>::Request,
        transport: F,
    ) -> Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        S: DeliverySelection,
        F: Fn(AcceptedDocument<<S::Delivery as DurableRequests>::Request>) -> Fut
            + Send
            + Sync
            + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        self.invoke_scoped_capability_once(
            storage,
            (grant, id, expires_at, request, transport),
            |bundle, (grant, id, expires_at, request, transport), authority, _| async move {
                let user = authority.revalidate(&grant).await?;
                let repository = bundle.delivery_store()?;
                if repository.domain() != RequestDomain::Delivery {
                    return Err(IdentityError::Configuration("delivery request domain"));
                }
                let accepted = repository
                    .accept(user.id(), id, expires_at, request)
                    .await?;
                transport(accepted).await
            },
        )
    }
    /// Acknowledge selected notification acceptance before the actual configured
    /// application callback receives its original moved payload.
    pub fn notify<A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: SelfGrant,
        id: uuid::Uuid,
        expires_at: Option<time::OffsetDateTime>,
        request: <S::Notifications as DurableRequests>::Request,
        dispatch: F,
    ) -> Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        S: NotificationSelection,
        F: Fn(AcceptedDocument<<S::Notifications as DurableRequests>::Request>) -> Fut
            + Send
            + Sync
            + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        self.invoke_scoped_capability_once(
            storage,
            (grant, id, expires_at, request, dispatch),
            |bundle, (grant, id, expires_at, request, dispatch), authority, _| async move {
                let user = authority.revalidate(&grant).await?;
                let repository = bundle.notification_store()?;
                if repository.domain() != RequestDomain::Notification {
                    return Err(IdentityError::Configuration("notification request domain"));
                }
                let accepted = repository
                    .accept(user.id(), id, expires_at, request)
                    .await?;
                dispatch(accepted).await
            },
        )
    }
    /// Persist an export/delete request after recent self proof and pass its
    /// receipt to an application-owned acceptance hook. No inventory or worker
    /// engine is supplied and acceptance is not job completion.
    pub fn request_personal_data_job<A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: RecentSelfGrant,
        id: uuid::Uuid,
        expires_at: Option<time::OffsetDateTime>,
        request: <S::Jobs as DurableRequests>::Request,
        accept: F,
    ) -> Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        S: JobSelection,
        F: Fn(AcceptedDocument<<S::Jobs as DurableRequests>::Request>) -> Fut
            + Send
            + Sync
            + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        self.invoke_scoped_capability_once(
            storage,
            (grant, id, expires_at, request, accept),
            |bundle, (grant, id, expires_at, request, accept), authority, _| async move {
                let user = authority.revalidate_recent(&grant).await?;
                let repository = bundle.job_store()?;
                if repository.domain() != RequestDomain::Job {
                    return Err(IdentityError::Configuration("job request domain"));
                }
                let accepted = repository
                    .accept(user.id(), id, expires_at, request)
                    .await?;
                accept(accepted).await
            },
        )
    }
    /// Inspect this owner's durable job request/status under current self authority.
    /// Corruption/availability remain failures, distinct from absent status.
    pub fn personal_data_job<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: SelfGrant,
        id: uuid::Uuid,
    ) -> Effect<Option<VersionedDocument<<S::Jobs as DurableRequests>::Request>>, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        S: JobSelection,
    {
        self.invoke_scoped_capability_once(
            storage,
            (grant, id),
            |bundle, (grant, id), authority, _| async move {
                let user = authority.revalidate(&grant).await?;
                let repository = bundle.job_store()?;
                if repository.domain() != RequestDomain::Job {
                    return Err(IdentityError::Configuration("job request domain"));
                }
                let state = repository
                    .find(user.id(), id, authority.clock().now())
                    .await?;
                authority.revalidate(&grant).await?;
                Ok(state)
            },
        )
    }
    /// Exact upfront demand for [`Self::authorization_stage`], covering both anonymous and
    /// authenticated authorization branches plus the retained regional capture of `A`.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn authorization_stage_demand<E, R, A>() -> Result<IdentityOperationDemand, MemoryError>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserLifecycleManager,
        P: PrincipalSelection,
        P::Principal: PrincipalComponents<Users<C::Native>>,
        A: identity_rs::identity::axum::AuthorizationPolicy + 'static,
    {
        let anon = invoke_scoped_demand_for::<S, C, P, M, _, _, E, R, _, _>(
            &run_authorization_anonymous::<S::Backend, P, A>,
        )?;
        let anon = IdentityOperationDemand {
            recipe: anon.recipe.add_frames(1, std::alloc::Layout::new::<A>())?,
            ..anon
        };
        let auth = invoke_non_password_demand_for::<S, C, P, M, _, _, E, R, _, _>(
            &run_authorization_authenticated::<S::Backend, C::Native, P, A>,
        )?;
        let auth = IdentityOperationDemand {
            recipe: auth.recipe.add_frames(1, std::alloc::Layout::new::<A>())?,
            ..auth
        };
        anon.union(auth)
    }

    /// Apply a selected native authorization policy before a route or route collection.
    /// Only this definition's privately verified grant supplies identity. Principal claims
    /// are generated from current native account/role sources, never request extensions.
    /// Native challenges remain 401 and insufficient roles/claims/permissions remain 403.
    pub fn authorization_stage<E, R, A>(
        &self,
        storage: &EffectConstruction<R, E>,
        policy: A,
    ) -> impl Fn(effect_server::Request) -> Effect<(), E, R> + Send + Sync + 'static
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserLifecycleManager,
        P: PrincipalSelection,
        P::Principal: PrincipalComponents<Users<C::Native>>,
        A: identity_rs::identity::axum::AuthorizationPolicy + 'static,
    {
        let state = (|| {
            let stage_storage = storage.try_clone()?;
            let policy = stage_storage.capture(policy)?;
            let definition = self.try_clone()?;
            Ok((stage_storage, policy, definition))
        })()
        .map_err(|error| Effect::construction_refused(storage, error));
        move |request| {
            let (stage_storage, policy, definition) = match &state {
                Ok(ready) => ready,
                Err(refused) => return refused.clone(),
            };
            let policy = match policy.try_clone() {
                Ok(policy) => policy,
                Err(error) => return Effect::construction_refused(stage_storage, error),
            };
            let has_actor =
                request.with_extensions(|extensions| extensions.get::<SelfGrant>().is_some());
            if !has_actor {
                return definition.invoke_scoped_once(
                    stage_storage,
                    (request, policy),
                    run_authorization_anonymous::<S::Backend, P, A>,
                );
            }
            definition.invoke_non_password_once(
                stage_storage,
                (request, policy),
                run_authorization_authenticated::<S::Backend, C::Native, P, A>,
            )
        }
    }

    /// Exact upfront demand for [`Self::cookie_stage`] and [`Self::prepared_cookie_stage`],
    /// covering the fast no-cookie path, prepared header admission + bind, and full verification.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn cookie_stage_demand<E, R>() -> Result<IdentityOperationDemand, MemoryError>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>:
            identity_rs::identity::principal::security_stamp::SecurityStampUserAccessor,
        P: TicketSelection + PrincipalSelection,
        P::Service: CookieSessionService,
        P::Principal: PrincipalComponents<Users<C::Native>>,
    {
        let inner = invoke_non_password_demand_for::<S, C, P, M, _, _, E, R, _, _>(
            &run_authenticate_cookie_request::<S::Backend, C::Native, P>,
        )?;
        Self::prepared_stage_bind_demand::<E, R>(inner)
    }

    /// Trusted cookie authentication stage for Web/Server policy composition.
    /// Current private authority and native renewal/removal stay in the request scope.
    pub fn cookie_stage<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
    ) -> impl Fn(effect_server::Request) -> Effect<bool, E, R> + Send + Sync + 'static
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>:
            identity_rs::identity::principal::security_stamp::SecurityStampUserAccessor,
        P: TicketSelection + PrincipalSelection,
        P::Service: CookieSessionService,
        P::Principal: PrincipalComponents<Users<C::Native>>,
    {
        self.cookie_stage_with_limit(storage, None)
    }

    /// Select prepared admission and a maximum aggregate Cookie header size
    /// for the installed Web authentication hook, including each field name.
    /// The original map is borrowed by the same native ticket validator.
    pub fn prepared_cookie_stage<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        bytes: NonZeroUsize,
    ) -> impl Fn(effect_server::Request) -> Effect<bool, E, R> + Send + Sync + 'static
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>:
            identity_rs::identity::principal::security_stamp::SecurityStampUserAccessor,
        P: TicketSelection + PrincipalSelection,
        P::Service: CookieSessionService,
        P::Principal: PrincipalComponents<Users<C::Native>>,
    {
        self.cookie_stage_with_limit(storage, Some(bytes))
    }

    /// Build the cookie authentication stage with its explicit input byte ceiling.
    fn cookie_stage_with_limit<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        bytes: Option<NonZeroUsize>,
    ) -> impl Fn(effect_server::Request) -> Effect<bool, E, R> + Send + Sync + 'static
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>:
            identity_rs::identity::principal::security_stamp::SecurityStampUserAccessor,
        P: TicketSelection + PrincipalSelection,
        P::Service: CookieSessionService,
        P::Principal: PrincipalComponents<Users<C::Native>>,
    {
        let state = (|| {
            let stage_storage = storage.try_clone()?;
            let definition = self.try_clone()?;
            Ok((stage_storage, definition))
        })()
        .map_err(|error| Effect::construction_refused(storage, error));
        move |request: effect_server::Request| {
            let (stage_storage, definition) = match &state {
                Ok(ready) => ready,
                Err(refused) => return refused.clone(),
            };
            if request.headers().get(http::header::COOKIE).is_none()
                && (bytes.is_none() || definition.is_prepared())
                && definition.policies().principal_policy().is_ok()
                && definition.policies().ticket_service().is_ok()
            {
                return effect_sync! { storage: stage_storage, body: || false, };
            }
            match bytes {
                Some(bytes) => {
                    let admit = definition.prepared_header_admission(
                        stage_storage,
                        request,
                        http::header::COOKIE,
                        bytes,
                    );
                    let bind_definition = match definition.try_clone() {
                        Ok(definition) => definition,
                        Err(error) => return Effect::construction_refused(stage_storage, error),
                    };
                    let bind_storage = match stage_storage.try_clone() {
                        Ok(storage) => storage,
                        Err(error) => return Effect::construction_refused(stage_storage, error),
                    };
                    effect! {
                        bind;
                        storage: stage_storage,
                        program: admit,
                        body: move |(request, admission)| {
                            bind_definition.authenticate_cookie_request(
                                &bind_storage,
                                request,
                                Some(admission),
                            )
                        },
                    }
                }
                None => definition.authenticate_cookie_request(stage_storage, request, None),
            }
        }
    }

    /// Exact upfront demand for [`Self::selected_bearer_stage`] and [`Self::prepared_bearer_stage`],
    /// covering preflight ignore/reject paths, prepared header admission + bind, and full verification.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn prepared_bearer_stage_demand<E, R>() -> Result<IdentityOperationDemand, MemoryError>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserLifecycleManager,
        P: TokenSelection,
        P::Provider: UserTokenProvider<IdentityUser>,
    {
        let inner = invoke_non_password_demand_for::<S, C, P, M, _, _, E, R, _, _>(
            &run_authenticate_selected_bearer::<S::Backend, C::Native, P>,
        )?;
        let bound = Self::prepared_stage_bind_demand::<E, R>(inner)?;
        let reject_recipe = std::alloc::Layout::new::<(
            MetadataLock<std::mem::MaybeUninit<Exit<bool, E>>>,
            fn(MemoryError) -> E,
        )>();
        let reject_demand = IdentityOperationDemand {
            recipe: IdentityRecipeDemand::new(1, reject_recipe),
            work_frames: IdentityOperationDemand::NATIVE_LEAF_WORK_FRAMES,
            work_layout: Effect::<bool, E, R>::sync_execution_layout()?,
            cleanup_frames: 0,
            cleanup_layout: std::alloc::Layout::new::<()>(),
            detached_cancellations: 0,
        };
        bound.union(reject_demand)
    }

    /// Authenticate access credentials with the selected D18 provider and the actual
    /// configured current-user manager, including protected personal-data adaptation.
    /// Native malformed/rejected proofs deny; original provider/storage failures remain errors.
    pub fn selected_bearer_stage<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
    ) -> impl Fn(effect_server::Request) -> Effect<bool, E, R> + Send + Sync + 'static
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserLifecycleManager,
        P: TokenSelection,
        P::Provider: UserTokenProvider<IdentityUser>,
    {
        let state = (|| {
            let stage_storage = storage.try_clone()?;
            let definition = self.try_clone()?;
            Ok((stage_storage, definition))
        })()
        .map_err(|error| Effect::construction_refused(storage, error));
        move |request| {
            let (stage_storage, definition) = match &state {
                Ok(ready) => ready,
                Err(refused) => return refused.clone(),
            };
            definition.authenticate_selected_bearer(stage_storage, request, None)
        }
    }

    /// Select prepared admission and a maximum Authorization header byte size
    /// including its name, for Web's existing authentication hook.
    pub fn prepared_bearer_stage<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        bytes: NonZeroUsize,
    ) -> impl Fn(effect_server::Request) -> Effect<bool, E, R> + Send + Sync + 'static
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserLifecycleManager,
        P: TokenSelection,
        P::Provider: UserTokenProvider<IdentityUser>,
    {
        let state = (|| {
            let stage_storage = storage.try_clone()?;
            let definition = self.try_clone()?;
            Ok((stage_storage, definition))
        })()
        .map_err(|error| Effect::construction_refused(storage, error));
        move |request| {
            let (stage_storage, definition) = match &state {
                Ok(ready) => ready,
                Err(refused) => return refused.clone(),
            };
            if definition.is_prepared()
                && request.headers().get(http::header::AUTHORIZATION).is_none()
            {
                return effect_sync! { storage: stage_storage, body: || false, };
            }
            let admit = definition.prepared_header_admission(
                stage_storage,
                request,
                http::header::AUTHORIZATION,
                bytes,
            );
            let bind_definition = match definition.try_clone() {
                Ok(definition) => definition,
                Err(error) => return Effect::construction_refused(stage_storage, error),
            };
            let bind_storage = match stage_storage.try_clone() {
                Ok(storage) => storage,
                Err(error) => return Effect::construction_refused(stage_storage, error),
            };
            effect! {
                bind;
                storage: stage_storage,
                program: admit,
                body: move |(request, admission)| {
                    bind_definition.authenticate_selected_bearer(
                        &bind_storage,
                        request,
                        Some(admission),
                    )
                },
            }
        }
    }

    /// Run bearer authentication through the selected verifier and current authority
    /// using the request retained by this one-shot workflow.
    fn authenticate_selected_bearer<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        request: effect_server::Request,
        admission: Option<PreparedNonPasswordInvocation<S::Backend>>,
    ) -> Effect<bool, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserLifecycleManager,
        P: TokenSelection,
        P::Provider: UserTokenProvider<IdentityUser>,
    {
        let user_id = match selected_bearer_preflight(&request) {
            SelectedBearerPreflight::Ignore => {
                return effect_sync! { storage: storage, body: || false, };
            }
            SelectedBearerPreflight::Reject(error) => {
                let exit = self.map_error_exit(error);
                return effect! { from_exit_once; storage: storage, exit: exit, };
            }
            SelectedBearerPreflight::Parsed(user_id) => user_id,
        };
        if let Some(admission) = admission {
            self.invoke_non_password_prepared_once(
                storage,
                admission,
                (request, user_id),
                run_authenticate_selected_bearer::<S::Backend, C::Native, P>,
            )
        } else {
            self.invoke_non_password_once(
                storage,
                (request, user_id),
                run_authenticate_selected_bearer::<S::Backend, C::Native, P>,
            )
        }
    }

    /// Shared upfront demand helper for prepared header admission + `bind` + inner stage effect.
    fn prepared_stage_bind_demand<E, R>(
        inner: IdentityOperationDemand,
    ) -> Result<IdentityOperationDemand, MemoryError>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
    {
        type HeaderAdmissionPayload<S, C, P, M, R, E> = (
            IdentityDefinition<S, C, P, M>,
            EffectConstruction<R, E>,
            effect_server::Request,
            http::HeaderName,
            NonZeroUsize,
        );
        let admit_recipe =
            try_sync_once_recipe_layout::<HeaderAdmissionPayload<S, C, P, M, R, E>, (), E>();
        let bind_recipe = composition_recipe_layout::<
            (
                effect_server::Request,
                PreparedNonPasswordInvocation<S::Backend>,
            ),
            E,
            R,
            (Self, EffectConstruction<R, E>),
        >();
        // Peak recipe frames during `RegionComposeNext::compose`:
        // 2 (`admit` + `bind`) still held until compose returns + 2 (`inner` recipe frames) = 4.
        // Peak recipe frames while `inner` executes: `inner.recipe.frame_count` (includes cache).
        let recipe_frames = inner.recipe.frame_count.max(4);
        let recipe_layout =
            layout_envelope(&[inner.recipe.frame_layout, admit_recipe, bind_recipe])?;
        let admit_sync_layout = Effect::<
            (
                effect_server::Request,
                PreparedNonPasswordInvocation<S::Backend>,
            ),
            E,
            R,
        >::sync_execution_layout()?;
        let bool_sync_layout = Effect::<bool, E, R>::sync_execution_layout()?;
        let work_layout =
            layout_envelope(&[inner.work_layout, admit_sync_layout, bool_sync_layout])?;
        // During `RegionComposeStart::run` (starting `admit`) and `Invoke -> RegionComposeNext`
        // (starting `inner`), `bind` holds `COMPOSE_HANDOFF_WORK_FRAMES` (5) while the child's
        // `step` reserves `NATIVE_LEAF_WORK_FRAMES` (5) => 10 work frames. While `inner` runs,
        // `bind` retains `COMPOSE_RETAINED_WORK_FRAMES` (3) in `finish` => `3 + inner.work_frames`.
        let bind_handoff_work = IdentityOperationDemand::COMPOSE_HANDOFF_WORK_FRAMES
            .checked_add(IdentityOperationDemand::NATIVE_LEAF_WORK_FRAMES)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let inner_under_bind = IdentityOperationDemand::COMPOSE_RETAINED_WORK_FRAMES
            .checked_add(inner.work_frames)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let work_frames = bind_handoff_work
            .max(inner_under_bind)
            .max(IdentityOperationDemand::SYNC_LEAF_WORK_FRAMES);
        Ok(IdentityOperationDemand {
            recipe: IdentityRecipeDemand::new(recipe_frames, recipe_layout),
            work_frames,
            work_layout,
            cleanup_frames: inner.cleanup_frames,
            cleanup_layout: inner.cleanup_layout,
            detached_cancellations: inner.detached_cancellations,
        })
    }

    /// Enforce prepared authentication header bounds inline before the selected workflow
    /// receives credential input, without boxing a future or claiming password permits.
    fn prepared_header_admission<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        request: effect_server::Request,
        header: http::HeaderName,
        bytes: NonZeroUsize,
    ) -> Effect<
        (
            effect_server::Request,
            PreparedNonPasswordInvocation<S::Backend>,
        ),
        E,
        R,
    >
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
    {
        let definition = match self.try_clone() {
            Ok(definition) => definition,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let run_storage = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        effect_try_sync! {
            once;
            storage: storage,
            body: move || {
                definition
                    .reserve_prepared_non_password_invocation()
                    .and_then(|admission| {
                        check_auth_header(&request, &header, bytes)?;
                        Ok((request, admission))
                    })
                    .map_err(|error| {
                        definition
                            .try_map_error(error)
                            .unwrap_or_else(|mem| run_storage.capacity_error(mem))
                    })
            },
            on_error: std::convert::identity,
        }
    }

    /// Seal genuine native primary proof into the selected browser context. Storage
    /// acknowledgment consumes this owned receipt; copying grants cannot establish
    /// one-use. External metadata uses its native external HTTP group or the explicit
    /// external completion workflow, preserving the original verifier evidence.
    pub fn retain_pending_browser<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        pending: PendingLoginGrant,
        headers: http::HeaderMap,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        P: BrowserSelection + TokenSelection,
        P::Browser: BrowserComponents<S::Backend>,
        P::Provider: UserTokenProvider<IdentityUser>,
    {
        self.invoke_scoped_once(
            storage,
            (pending, headers),
            |(pending, headers), authority, policies| async move {
                authority.validate_pending(&pending).await?;
                if pending.external.is_some() {
                    return Err(IdentityError::Configuration(
                        "external pending metadata requires its native external transport",
                    ));
                }
                let browser = policies
                    .browser_security()?
                    .bind_browser(authority.backend().clone(), authority.clock())?;
                browser
                    .authorize(&headers)
                    .await
                    .map_err(IdentityError::Policy)?;
                let binding = browser
                    .pending_binding(&headers)
                    .await
                    .map_err(IdentityError::Policy)?;
                let proof = pending
                    .native()?
                    .protect_external_pending(policies.token_provider()?, &binding)
                    .await
                    .map_err(IdentityError::Bearer)?;
                browser
                    .retain_pending(&headers, proof)
                    .await
                    .map_err(IdentityError::Policy)
            },
        )
    }
    /// Atomically consume one native browser-bound primary proof and invoke native
    /// purpose/current-account/admission verification before minting pending authority.
    /// Rejection after consumption requires fresh primary authentication.
    pub fn resume_pending_browser<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        headers: http::HeaderMap,
    ) -> Effect<Option<PendingLoginGrant>, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: ExternalLoginSignInManager,
        P: BrowserSelection + TokenSelection,
        P::Browser: BrowserComponents<S::Backend>,
        P::Provider: UserTokenProvider<IdentityUser>,
    {
        self.invoke_non_password_once(
            storage,
            headers,
            |native, headers, authority, policies| async move {
                let browser = policies
                    .browser_security()?
                    .bind_browser(authority.backend().clone(), authority.clock())?;
                browser
                    .authorize(&headers)
                    .await
                    .map_err(IdentityError::Policy)?;
                let Some((binding, proof)) = browser
                    .take_pending(&headers)
                    .await
                    .map_err(IdentityError::Policy)?
                else {
                    return Ok(None);
                };
                let Some(pending) = native
                    .resume_external_pending(policies.token_provider()?, &proof, &binding)
                    .await
                    .map_err(IdentityError::Native)?
                else {
                    return Ok(None);
                };
                let session = identity_rs::identity::SignInSession::from_verified(
                    identity_rs::identity::AuthenticationOutcome::AdditionalFactorRequired(pending),
                );
                Ok(Some(authority.pending(Arc::new(session))?))
            },
        )
    }
    /// Issue the selected native server-backed browser context and synchronizer
    /// material. Native response/body ownership and narrowed SQL outcomes survive
    /// the Effect boundary; no browser context is interpreted as authentication.
    pub fn issue_antiforgery<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        headers: http::HeaderMap,
    ) -> Effect<http::Response<axum::body::Body>, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        P: BrowserSelection + TicketSelection,
        P::Browser: BrowserComponents<S::Backend>,
        P::Service: CookieSessionService,
    {
        self.invoke_scoped_once(
            storage,
            headers,
            |headers, authority, policies| async move {
                let browser = policies
                    .browser_security()?
                    .bind_browser(authority.backend().clone(), authority.clock())?;
                if browser.auth_cookie_name() != policies.ticket_service()?.cookie_name() {
                    return Err(IdentityError::Configuration(
                        "browser authentication cookie mismatch",
                    ));
                }
                Ok(browser.issue(&headers).await)
            },
        )
    }

    /// Exact upfront demand for [`Self::selected_antiforgery_stage`], covering both
    /// the safe-method fast path and unsafe-method browser CSRF validation.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn selected_antiforgery_stage_demand<E, R>() -> Result<IdentityOperationDemand, MemoryError>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        P: BrowserSelection,
        P::Browser: BrowserComponents<S::Backend>,
    {
        let unsafe_demand = invoke_scoped_demand_for::<S, C, P, M, _, _, E, R, _, _>(
            &run_selected_antiforgery::<S::Backend, P>,
        )?;
        let safe_demand = IdentityOperationDemand {
            recipe: IdentityRecipeDemand::new(1, std::alloc::Layout::new::<()>()),
            work_frames: IdentityOperationDemand::SYNC_LEAF_WORK_FRAMES,
            work_layout: Effect::<bool, E, R>::sync_execution_layout()?,
            cleanup_frames: 0,
            cleanup_layout: std::alloc::Layout::new::<()>(),
            detached_cancellations: 0,
        };
        unsafe_demand.union(safe_demand)
    }

    /// Selected native CSRF factory retains the same original SQL failure carrier
    /// as the whole workflow, including browser context errors narrowed to status.
    pub fn selected_antiforgery_stage<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
    ) -> impl Fn(effect_server::Request) -> Effect<bool, E, R> + Send + Sync + 'static
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        P: BrowserSelection,
        P::Browser: BrowserComponents<S::Backend>,
    {
        let state = (|| {
            let stage_storage = storage.try_clone()?;
            let definition = self.try_clone()?;
            Ok((stage_storage, definition))
        })()
        .map_err(|error| Effect::construction_refused(storage, error));
        move |request: effect_server::Request| {
            let (stage_storage, definition) = match &state {
                Ok(ready) => ready,
                Err(refused) => return refused.clone(),
            };
            if matches!(
                *request.method(),
                http::Method::GET | http::Method::HEAD | http::Method::OPTIONS
            ) {
                return effect_sync! { storage: stage_storage, body: || true, };
            }
            definition.invoke_scoped_once(
                stage_storage,
                request,
                run_selected_antiforgery::<S::Backend, P>,
            )
        }
    }
    /// Remove the exact selected cookie and native browser context after current
    /// authorization. Browser invalidation must acknowledge before success.
    pub fn logout_cookie<E, R>(
        &self,
        storage: &EffectConstruction<R, E>,
        grant: SelfGrant,
        headers: http::HeaderMap,
    ) -> Effect<http::HeaderValue, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        C::Native: SignInService,
        Users<C::Native>: UserAuthenticationTokenManager,
        P: TicketSelection + BrowserSelection,
        P::Service: CookieSessionService,
        P::Browser: BrowserComponents<S::Backend>,
    {
        self.invoke_non_password_once(
            storage,
            (grant, headers),
            |native, (grant, headers), authority, policies| async move {
                let user =
                    revalidate_manager_user(&authority, native.user_manager(), &grant).await?;
                let browser = policies
                    .browser_security()?
                    .bind_browser(authority.backend().clone(), authority.clock())?;
                if browser.auth_cookie_name() != policies.ticket_service()?.cookie_name() {
                    return Err(IdentityError::Configuration(
                        "browser authentication cookie mismatch",
                    ));
                }
                browser
                    .authorize(&headers)
                    .await
                    .map_err(IdentityError::Policy)?;
                acknowledged(
                    native
                        .user_manager()
                        .remove_authentication_token(
                            &user,
                            &identity_rs::identity::tokens::bearer_login_provider(),
                            &identity_rs::identity::tokens::refresh_token_name(),
                        )
                        .await,
                )?;
                browser
                    .invalidate(&headers)
                    .await
                    .map_err(IdentityError::Policy)?;
                policies
                    .ticket_service()?
                    .sign_out_cookie()
                    .map_err(IdentityError::Ticket)
            },
        )
    }
}

/// Type-witness helper forwarding a concrete scoped operation function to
/// [`IdentityDefinition::invoke_scoped_once_frame_demand`].
fn invoke_scoped_demand_for<S, C, P, M, I, A, E, R, F, Fut>(
    _: &F,
) -> Result<IdentityOperationDemand, MemoryError>
where
    S: StoreSelection,
    C: Send + Sync + 'static,
    P: Send + Sync + 'static,
    M: Fn(IdentityError) -> E + Send + Sync + 'static,
    I: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
{
    IdentityDefinition::<S, C, P, M>::invoke_scoped_once_frame_demand::<I, A, E, R, F, Fut>()
}

/// Type-witness helper forwarding a concrete non-password operation function to
/// [`IdentityDefinition::invoke_non_password_once_frame_demand`].
fn invoke_non_password_demand_for<S, C, P, M, I, A, E, R, F, Fut>(
    _: &F,
) -> Result<IdentityOperationDemand, MemoryError>
where
    S: StoreSelection,
    C: IdentityComponents<S::Backend, P>,
    P: Send + Sync + 'static,
    M: Fn(IdentityError) -> E + Send + Sync + 'static,
    I: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(C::Native, I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
{
    IdentityDefinition::<S, C, P, M>::invoke_non_password_once_frame_demand::<I, A, E, R, F, Fut>()
}

/// Named cookie-request verification body shared between [`IdentityDefinition::cookie_stage`]
/// and [`IdentityDefinition::cookie_stage_demand`].
async fn run_authenticate_cookie_request<B, N, P>(
    native: N,
    request: effect_server::Request,
    authority: IdentityAuthority<B>,
    policies: Arc<P>,
) -> Result<bool, IdentityError>
where
    B: NativeBackend,
    N: SignInService,
    Users<N>: identity_rs::identity::principal::security_stamp::SecurityStampUserAccessor,
    P: TicketSelection + PrincipalSelection + Send + Sync + 'static,
    P::Service: CookieSessionService,
    P::Principal: PrincipalComponents<Users<N>>,
{
    let (authenticated, header) =
        match verify_cookie_headers(&native, request.headers(), &authority, policies.as_ref())
            .await?
        {
            VerifiedCookie::Missing => (false, None),
            VerifiedCookie::Rejected { removal } => (false, Some(removal)),
            VerifiedCookie::Authenticated {
                actor,
                renewal,
                user,
                epoch_before,
                ..
            } => {
                authority.cache_request_user(&request, *user, epoch_before, true);
                request.insert_extension(actor);
                (true, renewal)
            }
        };
    if let Some(header) = header {
        request.with_extensions(|extensions| {
            if let Some(headers) = extensions.get::<effect_server::ResponseHeaders>() {
                headers
                    .0
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .append(http::header::SET_COOKIE, header);
            }
        });
    }
    Ok(authenticated)
}

/// Named selected-bearer verification body shared between [`IdentityDefinition::prepared_bearer_stage`]
/// and [`IdentityDefinition::prepared_bearer_stage_demand`].
async fn run_authenticate_selected_bearer<B, N, P>(
    native: N,
    (request, user_id): (effect_server::Request, UserId),
    authority: IdentityAuthority<B>,
    policies: Arc<P>,
) -> Result<bool, IdentityError>
where
    B: NativeBackend,
    N: SignInService,
    Users<N>: UserLifecycleManager,
    P: TokenSelection + Send + Sync + 'static,
    P::Provider: UserTokenProvider<IdentityUser>,
{
    let Some(header) = request.headers().get(http::header::AUTHORIZATION) else {
        return Ok(false);
    };
    let Ok(text) = header.to_str() else {
        return Ok(false);
    };
    let Some((_, token)) = text.split_once(' ') else {
        return Ok(false);
    };
    let epoch_before = authority.current_user_epoch();
    let Some(user) = native
        .user_manager()
        .find_by_id(&user_id)
        .await
        .map_err(IdentityError::Native)?
    else {
        return Ok(false);
    };
    match identity_rs::identity::tokens::validate_user_access_token(
        policies.token_provider()?,
        token,
        &user,
    )
    .await
    {
        Ok(true) => {
            let actor = authority.bind_verified_user(&user, epoch_before).await?;
            authority.cache_request_user(&request, user, epoch_before, true);
            request.insert_extension(actor);
            Ok(true)
        }
        Ok(false) | Err(identity_rs::identity::tokens::BearerTokenError::InvalidToken) => Ok(false),
        Err(error) => Err(IdentityError::Bearer(error)),
    }
}

/// Named selected-antiforgery body shared between [`IdentityDefinition::selected_antiforgery_stage`]
/// and [`IdentityDefinition::selected_antiforgery_stage_demand`].
async fn run_selected_antiforgery<B, P>(
    request: effect_server::Request,
    authority: IdentityAuthority<B>,
    policies: Arc<P>,
) -> Result<bool, IdentityError>
where
    B: NativeBackend,
    P: BrowserSelection + Send + Sync + 'static,
    P::Browser: BrowserComponents<B>,
{
    let actor = request
        .with_extensions(|extensions| extensions.get::<SelfGrant>().cloned())
        .ok_or(IdentityError::Unauthorized)?;
    let browser = policies
        .browser_security()?
        .bind_browser(authority.backend().clone(), authority.clock())?;
    let grant = authority
        .protect_request_cached(&actor, &request, &browser)
        .await?;
    request.insert_extension(grant);
    Ok(true)
}

/// Named anonymous authorization-stage body shared with [`IdentityDefinition::authorization_stage_demand`].
async fn run_authorization_anonymous<B, P, A>(
    (request, policy): (effect_server::Request, SharedFrameValue<A>),
    _authority: IdentityAuthority<B>,
    _policies: Arc<P>,
) -> Result<(), IdentityError>
where
    B: NativeBackend,
    P: Send + Sync + 'static,
    A: identity_rs::identity::axum::AuthorizationPolicy + 'static,
{
    let _ = request;
    map_authorization_decision(policy.value().authorize(None).await)
}

/// Named authenticated authorization-stage body shared with [`IdentityDefinition::authorization_stage_demand`].
async fn run_authorization_authenticated<B, N, P, A>(
    native: N,
    (request, policy): (effect_server::Request, SharedFrameValue<A>),
    authority: IdentityAuthority<B>,
    policies: Arc<P>,
) -> Result<(), IdentityError>
where
    B: NativeBackend,
    N: SignInService,
    Users<N>: UserLifecycleManager,
    P: PrincipalSelection + Send + Sync + 'static,
    P::Principal: PrincipalComponents<Users<N>>,
    A: identity_rs::identity::axum::AuthorizationPolicy + 'static,
{
    let actor = request.with_extensions(|extensions| extensions.get::<SelfGrant>().cloned());
    let principal = if let Some(actor) = &actor {
        let role_source = NativeBackendRoleClaimsSource::new(authority.backend());
        let claims = if let Some(cached) = authority.cached_request_user(&request, actor, true)? {
            policies
                .principal_policy()?
                .create_with_roles(native.user_manager(), &role_source, &cached)
                .await
                .map_err(IdentityError::Native)?
        } else {
            let epoch_before = authority.current_user_epoch();
            let loaded = revalidate_manager_user(&authority, native.user_manager(), actor).await?;
            let claims = policies
                .principal_policy()?
                .create_with_roles(native.user_manager(), &role_source, &loaded)
                .await
                .map_err(IdentityError::Native)?;
            authority.cache_request_user(&request, loaded, epoch_before, true);
            claims
        };
        Some(claims)
    } else {
        None
    };
    let decision = policy.value().authorize(principal.as_ref()).await;
    if let Some(actor) = &actor {
        authority.revalidate(actor).await?;
    }
    map_authorization_decision(decision)
}
