//! Privately constructed Identity authority bound to storage, freshness and versions.
//!
//! Persisted snapshots and arbitrary HTTP extensions are not authentication proof.
//! Trusted native verification precedes grant issuance; each mutation/emitted view
//! reloads current security state. Native manager workflows still span independent
//! acknowledged store transactions rather than one implicit business transaction.

use crate::{
    IdentityError,
    capabilities::NativeBackend,
    demand::{PartitionDemand, regional_owner_partition_demand},
};
use effect::{
    EffectConstruction, PreparedAdmissionError,
    memory::{
        MemoryError, MetadataLock, PreparedMemory, RegionAllocator, RegionId, RegionalOwner,
        SharedFrameValue,
    },
};
use identity_rs::identity::{
    CompletedAuthentication,
    models::{ConcurrencyStamp, IdentityUser, RoleId, SecurityStamp, UserId},
};
use std::{alloc::Layout, future::Future, sync::Arc};
use time::{Duration, OffsetDateTime};

/// Explicit native UTC function selection; arbitrary environment captures do not
/// fit the upstream fn-pointer clock contract and are not bridged through globals.
#[derive(Clone, Copy)]
pub struct IdentityClock {
    /// The selected UTC callable retained by all compatible native components.
    utc_now: fn() -> OffsetDateTime,
}
impl IdentityClock {
    /// Select the compatible native UTC callable without reading the clock.
    pub const fn new(utc_now: fn() -> OffsetDateTime) -> Self {
        Self { utc_now }
    }
    /// Borrow the native-compatible callable for configured token/session services.
    #[must_use]
    pub const fn callable(self) -> fn() -> OffsetDateTime {
        self.utc_now
    }
    /// Read native UTC lazily at an actual operation boundary.
    #[must_use]
    pub fn now(self) -> OffsetDateTime {
        (self.utc_now)()
    }
}
/// Caller-selected finite grant lifetimes; no operational duration defaults exist.
#[derive(Clone, Copy)]
pub struct GrantPolicy {
    /// Maximum age of ordinary verified self authority.
    pub self_lifetime: Duration,
    /// Maximum age of fresh completed authentication for sensitive changes.
    pub recent_lifetime: Duration,
}
impl GrantPolicy {
    /// Reject nonpositive lifetimes and recent authority broader than ordinary authority.
    ///
    /// # Errors
    ///
    /// Returns a configuration error for nonpositive lifetimes or recent authority broader than ordinary authority.
    pub fn validate(self) -> Result<Self, IdentityError> {
        if self.self_lifetime <= Duration::ZERO
            || self.recent_lifetime <= Duration::ZERO
            || self.recent_lifetime > self.self_lifetime
        {
            return Err(IdentityError::Configuration("grant lifetimes"));
        }
        Ok(self)
    }
}
/// Private definition generation; identical pools do not make different definitions interchangeable.
/// Non-zero-sized so every distinct live `RegionalOwner` or `Arc` occupies a unique address.
pub(crate) struct AuthorityIdentity(u8);

/// Ordinary or region-owned authority identity generation.
pub(crate) enum AuthorityIdentityOwner {
    /// Ordinary heap-shared identity generation.
    Ordinary(#[doc = "Ordinary shared authority identity."] Arc<AuthorityIdentity>),
    /// Region-allocated identity generation owned by `PreparedMemory`.
    Prepared(
        #[doc = "Region-owned authority identity."]
        RegionalOwner<AuthorityIdentity, RegionAllocator<'static>>,
    ),
    /// Deferred ownership refusal recorded when infallible `Clone` could not retain the owner.
    Refused(#[doc = "Memory error deferred from infallible clone."] MemoryError),
}

impl AuthorityIdentityOwner {
    /// Fallibly retain the same authority identity generation without panicking.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(id) => Ok(Self::Ordinary(Arc::clone(id))),
            Self::Prepared(id) => Ok(Self::Prepared(id.try_clone()?)),
            Self::Refused(error) => Err(*error),
        }
    }

    /// Compare whether two owners represent the exact same live authority generation.
    pub(crate) fn same_identity(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Ordinary(left), Self::Ordinary(right)) => Arc::ptr_eq(left, right),
            (Self::Prepared(left), Self::Prepared(right)) => {
                std::ptr::eq(std::ptr::from_ref(&**left), std::ptr::from_ref(&**right))
                    && left.0 == right.0
            }
            (Self::Ordinary(_), Self::Prepared(_) | Self::Refused(_))
            | (Self::Prepared(_), Self::Ordinary(_) | Self::Refused(_))
            | (Self::Refused(_), _) => false,
        }
    }

    /// Reject a refused deferred clone with its exact memory error.
    pub(crate) const fn check_live(&self) -> Result<(), IdentityError> {
        match self {
            Self::Ordinary(_) | Self::Prepared(_) => Ok(()),
            Self::Refused(error) => Err(IdentityError::Admission(PreparedAdmissionError::Memory(
                *error,
            ))),
        }
    }
}

impl Clone for AuthorityIdentityOwner {
    /// Retain the same generation, deferring regional owner-limit refusal without panicking.
    fn clone(&self) -> Self {
        self.try_clone().unwrap_or_else(Self::Refused)
    }
}

/// Shared immutable verified authority binding; sensitive native version accessors
/// require owned stamp conversion, not cloning account/request/credential payloads.
struct GrantBinding {
    /// Exact issuing definition generation.
    authority: AuthorityIdentityOwner,
    /// Stable native verified account identity.
    user: UserId,
    /// Native credential-invalidating security version.
    security: SecurityStamp,
    /// Native metadata revision at issuance, checked again before protected work.
    concurrency: ConcurrencyStamp,
    /// Explicit UTC issuance instant; a backwards clock does not extend authority.
    issued: OffsetDateTime,
    /// Caller-policy expiry bound.
    expires: OffsetDateTime,
}
/// Verified ordinary self authority. Clone retains the same binding and expiry;
/// it does not renew authentication or establish one-use protocol consumption.
#[derive(Clone)]
pub struct SelfGrant(
    #[doc = "Verified immutable actor, version and expiry binding."] Arc<GrantBinding>,
);
impl SelfGrant {
    /// Stable actor ID for application-owned permission/resource selection.
    #[must_use]
    pub fn user_id(&self) -> UserId {
        self.0.user
    }
    /// Original expiry; copying this service evidence cannot extend it.
    #[must_use]
    pub fn expires_at(&self) -> OffsetDateTime {
        self.0.expires
    }
}
/// Fresh completion required by sensitive self workflows; construction is private
/// to actual native sign-in completion and refresh cannot mint it.
pub struct RecentSelfGrant {
    /// Original verified self binding retained without renewing its proof.
    actor: SelfGrant,
    /// Additional tighter freshness bound selected by the application.
    expires: OffsetDateTime,
}
impl RecentSelfGrant {
    /// Borrow the underlying verified self grant for internal revalidation helpers.
    pub(crate) const fn actor(&self) -> &SelfGrant {
        &self.actor
    }
}
/// Server-origin/CSRF proof for one concrete native request. It remains paired
/// with current self authority and is rechecked with the selected native browser service.
#[derive(Clone)]
pub struct ProtectedRequestGrant {
    /// Verified current actor, distinct from browser context proof.
    actor: SelfGrant,
    /// Exact method/resource of the request authorized by native browser policy.
    method: http::Method,
    /// URI binding avoids reusing a proof at another application mutation path.
    uri: http::Uri,
}
/// Owned native pending primary evidence for one factor completion, never self authority.
/// No Clone/Serialize or public constructor can mint another pending completion.
pub struct PendingLoginGrant {
    /// Exact issuing definition generation.
    authority: AuthorityIdentityOwner,
    /// Native verified primary evidence; plaintext request claims never enter this slot.
    session: Arc<identity_rs::identity::SignInSession>,
    /// Expiry from explicit application grant policy.
    expires: OffsetDateTime,
    /// Original external evidence retained for token acknowledgment after factor completion.
    pub(crate) external: Option<VerifiedExternalGrant>,
}
impl PendingLoginGrant {
    /// Borrow the original native primary evidence without copying its account payload.
    pub(crate) fn native(
        &self,
    ) -> Result<&identity_rs::identity::PendingAuthentication, IdentityError> {
        self.session.pending().ok_or(IdentityError::Unauthorized)
    }
}
/// Owned enrollment authorization bound to sensitive self authority and one native
/// stored ceremony; native challenge consumption still establishes actual one-use.
pub struct EnrollmentGrant {
    /// Privately minted recent self authority.
    recent: RecentSelfGrant,
    /// Actual native ceremony identity, not a caller-supplied proof object.
    pub(crate) options: Arc<identity_rs::identity::passkeys::PublicKeyCredentialCreationOptions>,
}
/// Native trusted external verification receipt. It is primary evidence, not an MFA bypass.
pub struct VerifiedExternalGrant {
    /// Exact selected definition generation.
    authority: AuthorityIdentityOwner,
    /// Privately minted upstream receipt from its selected external verifier.
    pub(crate) evidence: identity_rs::identity::external::VerifiedExternalIdentity,
    /// Explicit native UTC deadline for consuming this proof in a workflow.
    expires: OffsetDateTime,
}
/// Trusted application decision at an exact permission-policy revision.
pub struct PermissionDecision {
    /// Explicit decision; absence/errors must deny rather than become an empty grant.
    pub allowed: bool,
    /// Application-owned permission-policy revision, revalidated at every protected action.
    pub revision: uuid::Uuid,
    /// Explicit application permission expiry, bounded again by actor expiry.
    pub expires_at: OffsetDateTime,
    /// Trusted application's exact native target/scope, never a request-supplied
    /// replacement ID paired with an independently authorized resource string.
    pub target: PermissionTarget,
    /// Exact native operation approved by the application, separate from its action vocabulary.
    pub operation: PermissionOperation,
}
/// Typed application-owned target for exact permission/administrative scope binding.
#[derive(Clone, PartialEq, Eq)]
pub enum PermissionTarget {
    /// One stable native account identity.
    Account(#[doc = "Exact stable account identity authorized by the decision."] UserId),
    /// One stable native role identity.
    Role(#[doc = "Exact stable role identity authorized by the decision."] RoleId),
    /// Explicit account query/creation scope, subject to per-record visibility.
    Accounts,
    /// Explicit role query/creation scope, subject to per-record visibility.
    Roles,
    /// Application-owned non-native resource identity; it cannot substitute for a native target.
    Application(#[doc = "Exact application-selected resource or operation identity."] Arc<str>),
}
/// Native operation binding prevents a valid read grant authorizing a different mutation.
/// Application policy still selects its own action/resource strings and revision.
#[derive(Clone, PartialEq, Eq)]
pub enum PermissionOperation {
    /// Emit finite account views under per-record visibility checks.
    AccountsRead,
    /// Execute an explicitly selected administrative account mutation.
    AccountMutation,
    /// Add a current account to the application-authorized role resource.
    MembershipAdd,
    /// Remove current membership in the application-authorized role resource.
    MembershipRemove,
    /// Emit finite role views under per-record visibility checks.
    RolesRead,
    /// Create a native role using selected validation and normalization.
    RoleCreate,
    /// Rename the exact native role while preserving stable identity.
    RoleRename,
    /// Delete the exact native role and its native membership/claim effects.
    RoleDelete,
    /// Add one claim to the exact native role.
    RoleClaimAdd,
    /// Remove one claim from the exact native role.
    RoleClaimRemove,
    /// Application-owned callback operation, requiring its exact selected name.
    Application(#[doc = "Exact application-selected resource or operation identity."] Arc<str>),
}
/// Private actor/action/resource/revision-bound application permission authority.
pub struct PermissionGrant {
    /// Original verified actor whose current security state is reloaded.
    actor: SelfGrant,
    /// Exact selected action, never a wildcard invented by the extension.
    action: Arc<str>,
    /// Exact application-owned resource descriptor.
    resource: Arc<str>,
    /// Selected permission-policy revision requiring fresh approval on use.
    revision: uuid::Uuid,
    /// Tighter actor/permission expiry bound.
    expires: OffsetDateTime,
    /// Exact selected native target/scope acknowledged by trusted application policy.
    target: PermissionTarget,
    /// Immutable native operation acknowledged by the application policy.
    operation: PermissionOperation,
}
impl PermissionGrant {
    /// Inspect the original immutable target binding without manufacturing a grant.
    #[must_use]
    pub const fn target(&self) -> &PermissionTarget {
        &self.target
    }
    /// Inspect the exact operation without broadening private authority.
    #[must_use]
    pub const fn operation(&self) -> &PermissionOperation {
        &self.operation
    }
    /// Inspect the exact policy-decision revision bound when this grant was minted.
    #[must_use]
    pub const fn revision(&self) -> uuid::Uuid {
        self.revision
    }
    /// Inspect the exact UTC expiry bound of this permission grant.
    #[must_use]
    pub const fn expires_at(&self) -> OffsetDateTime {
        self.expires
    }
}
/// Query scope retaining its approved permission, revalidated for each emitted view.
pub struct ScopeGrant {
    /// Exact actor/query action/resource/revision binding.
    permission: PermissionGrant,
}
impl ScopeGrant {
    /// Inspect the original selected query collection without broadening permission.
    #[must_use]
    pub const fn target(&self) -> &PermissionTarget {
        self.permission.target()
    }
    /// Original operation selection used by query workflows.
    #[must_use]
    pub const fn operation(&self) -> &PermissionOperation {
        self.permission.operation()
    }
}
/// Role-target authority retains both approved actor permission and current native role revision.
pub struct RoleGrant {
    /// Approved application actor/action/resource binding.
    permission: PermissionGrant,
    /// Stable role identity surviving rename.
    role: RoleId,
    /// Native role concurrency revision checked before administrative mutation.
    concurrency: ConcurrencyStamp,
}
/// Private request-scoped cache of a verified `IdentityUser`, fenced by authority,
/// storage configuration identity, and monotonic user-mutation epoch.
#[derive(Clone)]
struct CachedRequestUser {
    /// Exact issuing authority generation.
    authority: AuthorityIdentityOwner,
    /// Exact storage identity whose epoch invalidates this cached user on mutation.
    storage: Arc<crate::capabilities::StorageIdentity>,
    /// User-mutation epoch observed prior to loading `user`.
    epoch: u64,
    /// Verified native user aggregate retained across stages of one request.
    user: Arc<IdentityUser>,
    /// Whether `user` was loaded via the configured user manager (including personal-data decryption).
    decrypted: bool,
}

/// Per-invocation cached user aggregate fenced by the storage mutation epoch.
pub(crate) struct CachedInvocationUser {
    /// User-mutation epoch observed prior to loading `user`.
    epoch: u64,
    /// Verified user aggregate loaded during this invocation.
    user: IdentityUser,
}

/// Per-invocation user cache backed by a regional `EffectConstruction` frame when
/// storage tracks mutation epochs, or absent when no epoch tracking exists.
pub(crate) enum InvocationCache {
    /// No per-invocation cache (shared definition authority or epoch-less backend).
    None,
    /// Regionally captured per-invocation user cache.
    Prepared(
        #[doc = "Regionally owned per-invocation user cache cell."]
        SharedFrameValue<MetadataLock<Option<CachedInvocationUser>>>,
    ),
    /// Deferred ownership refusal recorded when infallible `Clone` could not retain the frame.
    Refused(#[doc = "Memory error deferred from infallible clone."] MemoryError),
}

impl InvocationCache {
    /// Exact recipe-frame layout for one regionally captured invocation cache.
    pub(crate) const fn frame_layout() -> Layout {
        Layout::new::<MetadataLock<Option<CachedInvocationUser>>>()
    }

    /// Capture a fresh empty invocation cache cell in the supplied regional construction pool.
    pub(crate) fn capture<R, E>(storage: &EffectConstruction<R, E>) -> Result<Self, MemoryError> {
        Ok(Self::Prepared(storage.capture(MetadataLock::new(None))?))
    }

    /// Fallibly retain the same invocation cache without panicking.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::None => Ok(Self::None),
            Self::Prepared(cell) => Ok(Self::Prepared(cell.try_clone()?)),
            Self::Refused(error) => Err(*error),
        }
    }
}

impl Clone for InvocationCache {
    /// Retain the same cache frame, deferring owner-limit refusal without panicking.
    fn clone(&self) -> Self {
        self.try_clone().unwrap_or_else(Self::Refused)
    }
}

/// Trusted grant issuer retaining one real `SQLx` backend, clock and explicit policy.
#[derive(Clone)]
pub struct IdentityAuthority<B: NativeBackend> {
    /// Exact selected native account/role persistence, never memory fallback.
    backend: B,
    /// Selected compatible UTC clock used by all grant checks.
    clock: IdentityClock,
    /// Validated explicit freshness policy.
    policy: GrantPolicy,
    /// Private owner generation retained by all grants issued by this definition.
    pub(crate) identity: AuthorityIdentityOwner,
    /// Optional per-invocation user cache (`None` on shared definition authority).
    invocation_cache: InvocationCache,
}
impl<B: NativeBackend> IdentityAuthority<B> {
    /// Exact fresh-partition demand for [`Self::new_prepared`].
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the partition demand cannot be represented.
    pub fn prepared_partition_demand() -> Result<PartitionDemand, MemoryError> {
        regional_owner_partition_demand::<AuthorityIdentity>()
    }

    /// Exact recipe-frame layout required to capture one per-invocation user cache regionally.
    #[must_use]
    pub const fn invocation_cache_layout() -> Layout {
        InvocationCache::frame_layout()
    }

    /// Construct inert checked authority around the selected actual `SQLx` backend.
    ///
    /// # Errors
    ///
    /// Returns a configuration error for incompatible UTC clocks or invalid grant lifetimes.
    pub fn new(
        backend: B,
        clock: IdentityClock,
        policy: GrantPolicy,
    ) -> Result<Self, IdentityError> {
        if backend
            .utc_clock()
            .is_some_and(|selected| !std::ptr::fn_addr_eq(selected, clock.callable()))
        {
            return Err(IdentityError::Configuration(
                "identity store/component UTC clock mismatch",
            ));
        }
        Ok(Self {
            backend,
            clock,
            policy: policy.validate()?,
            identity: AuthorityIdentityOwner::Ordinary(Arc::new(AuthorityIdentity(0))),
            invocation_cache: InvocationCache::None,
        })
    }

    /// Construct inert checked authority whose private generation owner lives in `PreparedMemory`.
    ///
    /// # Errors
    ///
    /// Returns configuration errors for incompatible UTC clocks or invalid grant lifetimes,
    /// or admission memory errors if the regional owner cannot be allocated.
    pub fn new_prepared(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        backend: B,
        clock: IdentityClock,
        policy: GrantPolicy,
    ) -> Result<Self, IdentityError> {
        if backend
            .utc_clock()
            .is_some_and(|selected| !std::ptr::fn_addr_eq(selected, clock.callable()))
        {
            return Err(IdentityError::Configuration(
                "identity store/component UTC clock mismatch",
            ));
        }
        let policy = policy.validate()?;
        let allocator = memory
            .allocator(region)
            .map_err(|error| IdentityError::Admission(PreparedAdmissionError::Memory(error)))?;
        let identity = RegionalOwner::try_new_in(AuthorityIdentity(0), allocator)
            .map_err(|error| IdentityError::Admission(PreparedAdmissionError::Memory(error)))?;
        Ok(Self {
            backend,
            clock,
            policy,
            identity: AuthorityIdentityOwner::Prepared(identity),
            invocation_cache: InvocationCache::None,
        })
    }

    /// Fallibly retain this authority handle without panicking on regional owner-limit exhaustion.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the regional identity or invocation cache cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            backend: self.backend.clone(),
            clock: self.clock,
            policy: self.policy,
            identity: self.identity.try_clone()?,
            invocation_cache: self.invocation_cache.try_clone()?,
        })
    }

    /// Borrow the real backend for native interoperation and selected component factories.
    pub const fn backend(&self) -> &B {
        &self.backend
    }
    /// Borrow the selected UTC capability without creating a default clock.
    pub const fn clock(&self) -> IdentityClock {
        self.clock
    }
    /// Retain the same private grant owner while binding the whole invocation's
    /// actual native store diagnostic scope and regional per-invocation user cache.
    pub(crate) fn with_backend_cache(
        &self,
        backend: B,
        invocation_cache: InvocationCache,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            backend,
            clock: self.clock,
            policy: self.policy,
            identity: self.identity.try_clone()?,
            invocation_cache,
        })
    }
    /// Read the backend's current user-mutation epoch if this storage configuration tracks mutations.
    pub(crate) fn current_user_epoch(&self) -> Option<u64> {
        self.backend.configuration().identity.user_epoch()
    }
    /// Verify grant authority ownership and clock bounds without touching storage.
    pub(crate) fn check_self_grant_header(&self, grant: &SelfGrant) -> Result<(), IdentityError> {
        self.identity.check_live()?;
        grant.0.authority.check_live()?;
        if !self.identity.same_identity(&grant.0.authority) {
            return Err(IdentityError::WrongConfiguration);
        }
        let now = self.clock.now();
        if now < grant.0.issued || now >= grant.0.expires {
            return Err(IdentityError::StaleGrant);
        }
        Ok(())
    }
    /// Verify tighter recent-grant expiry before validating the underlying self grant.
    pub(crate) fn check_recent_grant_header(
        &self,
        grant: &RecentSelfGrant,
    ) -> Result<(), IdentityError> {
        if self.clock.now() >= grant.expires {
            return Err(IdentityError::StaleGrant);
        }
        self.check_self_grant_header(&grant.actor)
    }
    /// Verify that a loaded user aggregate still matches the grant's security and concurrency stamps.
    pub(crate) fn check_self_grant_stamps(
        grant: &SelfGrant,
        current: &IdentityUser,
    ) -> Result<(), IdentityError> {
        if current.security_stamp() != &grant.0.security
            || current.concurrency_stamp() != &grant.0.concurrency
        {
            return Err(IdentityError::StaleGrant);
        }
        Ok(())
    }
    /// Seed this invocation's cache when no user mutation occurred since `epoch`.
    pub(crate) fn seed_invocation_cache_if_unchanged(&self, epoch: u64, user: &IdentityUser) {
        if let InvocationCache::Prepared(cache) = &self.invocation_cache
            && self.current_user_epoch() == Some(epoch)
        {
            let entry = CachedInvocationUser {
                epoch,
                user: user.clone(),
            };
            cache.value().with(|slot| *slot = Some(entry));
        }
    }
    /// Cache a verified user aggregate on the request when storage tracks mutation epochs
    /// and no mutation occurred since `epoch_before`.
    pub(crate) fn cache_request_user(
        &self,
        request: &effect_server::Request,
        user: IdentityUser,
        epoch_before: Option<u64>,
        decrypted: bool,
    ) {
        let Some(epoch) = epoch_before else {
            return;
        };
        let storage = self.backend.configuration().identity;
        if storage.user_epoch() != Some(epoch) {
            return;
        }
        self.seed_invocation_cache_if_unchanged(epoch, &user);
        let Ok(authority) = self.identity.try_clone() else {
            return;
        };
        request.insert_extension(CachedRequestUser {
            authority,
            storage,
            epoch,
            user: Arc::new(user),
            decrypted,
        });
    }
    /// Return a request-cached verified user when authority, clock, storage identity,
    /// mutation epoch, decryption requirement, and native stamps all match.
    pub(crate) fn cached_request_user(
        &self,
        request: &effect_server::Request,
        grant: &SelfGrant,
        require_decrypted: bool,
    ) -> Result<Option<Arc<IdentityUser>>, IdentityError> {
        self.check_self_grant_header(grant)?;
        let storage = self.backend.configuration().identity;
        let Some(epoch) = storage.user_epoch() else {
            return Ok(None);
        };
        let cached =
            request.with_extensions(|extensions| extensions.get::<CachedRequestUser>().cloned());
        let Some(cached) = cached else {
            return Ok(None);
        };
        if !cached.authority.same_identity(&self.identity)
            || !Arc::ptr_eq(&cached.storage, &storage)
            || cached.epoch != epoch
            || (require_decrypted && !cached.decrypted)
            || cached.user.id() != grant.0.user
        {
            return Ok(None);
        }
        Self::check_self_grant_stamps(grant, &cached.user)?;
        self.seed_invocation_cache_if_unchanged(epoch, &cached.user);
        Ok(Some(cached.user))
    }
    /// Private issuance after a trusted native transport/provider invocation has
    /// verified this exact current aggregate; skips redundant DB reload when no mutation occurred.
    pub(crate) async fn bind_verified_user(
        &self,
        user: &IdentityUser,
        epoch_before: Option<u64>,
    ) -> Result<SelfGrant, IdentityError> {
        let grant = self.bind(user)?;
        if let Some(epoch) = epoch_before
            && self.current_user_epoch() == Some(epoch)
        {
            self.seed_invocation_cache_if_unchanged(epoch, user);
            return Ok(grant);
        }
        self.revalidate(&grant).await?;
        Ok(grant)
    }
    /// Load a current user, reusing this invocation's epoch-fenced cache when valid.
    async fn load_user_cached(&self, id: &UserId) -> Result<IdentityUser, IdentityError> {
        let epoch_before = self.current_user_epoch();
        match (&self.invocation_cache, epoch_before) {
            (InvocationCache::Refused(error), _) => {
                return Err(IdentityError::Admission(PreparedAdmissionError::Memory(
                    *error,
                )));
            }
            (InvocationCache::Prepared(cache), Some(epoch)) => {
                let cached = cache.value().with(|slot| {
                    slot.as_ref()
                        .filter(|entry| entry.epoch == epoch && entry.user.id() == *id)
                        .map(|entry| entry.user.clone())
                });
                if let Some(user) = cached {
                    return Ok(user);
                }
            }
            (InvocationCache::None, _) | (InvocationCache::Prepared(_), None) => {}
        }
        let current = self
            .load_user(id)
            .await?
            .ok_or(IdentityError::Unauthorized)?;
        if let Some(epoch) = epoch_before {
            self.seed_invocation_cache_if_unchanged(epoch, &current);
        }
        Ok(current)
    }
    /// Retain original diagnostics for a current persisted account reload.
    async fn load_user(&self, id: &UserId) -> Result<Option<IdentityUser>, IdentityError> {
        let backend = self.backend.try_scoped_or_reuse()?;
        let result = backend
            .find_user_by_id(id)
            .await
            .map_err(IdentityError::Store);
        backend.capture_outcome(result)
    }
    /// Retain original diagnostics for a current persisted role reload.
    async fn load_role(
        &self,
        id: &RoleId,
    ) -> Result<Option<identity_rs::identity::models::IdentityRole>, IdentityError> {
        let backend = self.backend.try_scoped_or_reuse()?;
        let result = backend
            .find_role_by_id(id)
            .await
            .map_err(IdentityError::Store);
        backend.capture_outcome(result)
    }
    /// Mint an immutable binding only after a trusted native verifier has established identity.
    fn bind(&self, user: &IdentityUser) -> Result<SelfGrant, IdentityError> {
        let authority = self
            .identity
            .try_clone()
            .map_err(|error| IdentityError::Admission(PreparedAdmissionError::Memory(error)))?;
        let issued = self.clock.now();
        let expires = issued
            .checked_add(self.policy.self_lifetime)
            .ok_or(IdentityError::Configuration("grant expiry overflow"))?;
        Ok(SelfGrant(Arc::new(GrantBinding {
            authority,
            user: user.id(),
            security: user.security_stamp().clone(),
            concurrency: user.concurrency_stamp().clone(),
            issued,
            expires,
        })))
    }
    /// Revalidate a verifier-produced native completion against currently persisted versions.
    ///
    /// # Errors
    ///
    /// Propagates account-load errors and rejects missing accounts, stale versions or unrepresentable grant expiry.
    pub async fn from_completed(
        &self,
        completed: &CompletedAuthentication,
    ) -> Result<SelfGrant, IdentityError> {
        let current = self.load_user_cached(&completed.user().id()).await?;
        if current.security_stamp() != completed.user().security_stamp()
            || current.concurrency_stamp() != completed.user().concurrency_stamp()
        {
            return Err(IdentityError::StaleGrant);
        }
        self.bind(&current)
    }
    /// Validate a bearer access token once and return both its minted grant and loaded user.
    pub(crate) async fn bearer_with_user<
        P: identity_rs::identity::tokens::UserTokenProvider<IdentityUser>,
    >(
        &self,
        provider: &P,
        token: &str,
    ) -> Result<Option<(SelfGrant, IdentityUser, Option<u64>)>, IdentityError> {
        let epoch_before = self.current_user_epoch();
        let backend = self.backend.try_scoped_or_reuse()?;
        let result =
            identity_rs::identity::tokens::validate_access_token(&backend, provider, token)
                .await
                .map_err(IdentityError::Bearer);
        let user = backend.capture_outcome(result)?;
        let Some(user) = user else { return Ok(None) };
        let grant = self.bind_verified_user(&user, epoch_before).await?;
        Ok(Some((grant, user, epoch_before)))
    }
    /// Native access-token validation reloads the account and invokes the selected
    /// provider/purpose before issuing self authority; arbitrary extensions are ignored.
    ///
    /// # Errors
    ///
    /// Propagates native token validation, backend diagnostic or grant revalidation errors. An unrecognized token returns `Ok(None)`.
    pub async fn bearer<P: identity_rs::identity::tokens::UserTokenProvider<IdentityUser>>(
        &self,
        provider: &P,
        token: &str,
    ) -> Result<Option<SelfGrant>, IdentityError> {
        Ok(self
            .bearer_with_user(provider, token)
            .await?
            .map(|(grant, _, _)| grant))
    }
    /// Recheck owner, expiry, clock direction, existence and both native versions
    /// immediately before mutation or each emitted authorized view.
    ///
    /// # Errors
    ///
    /// Rejects a foreign, expired or stale grant, a missing account, and backend account-load failures.
    pub async fn revalidate(&self, grant: &SelfGrant) -> Result<IdentityUser, IdentityError> {
        self.check_self_grant_header(grant)?;
        let current = self.load_user_cached(&grant.0.user).await?;
        Self::check_self_grant_stamps(grant, &current)?;
        Ok(current)
    }
    /// Mint tighter recent-self authority from an already-revalidated completion actor.
    pub(crate) fn recent_from_actor(
        &self,
        completed: &CompletedAuthentication,
        actor: SelfGrant,
    ) -> Result<RecentSelfGrant, IdentityError> {
        if completed.assurance() == identity_rs::identity::AuthenticationAssurance::Refresh {
            return Err(IdentityError::Unauthorized);
        }
        let expires = actor
            .0
            .issued
            .checked_add(self.policy.recent_lifetime)
            .ok_or(IdentityError::Configuration("recent grant expiry overflow"))?;
        Ok(RecentSelfGrant { actor, expires })
    }
    /// Revalidate the tighter recent proof before a sensitive self operation.
    ///
    /// # Errors
    ///
    /// Rejects expired recent proof and propagates ordinary self-grant revalidation errors.
    pub async fn revalidate_recent(
        &self,
        grant: &RecentSelfGrant,
    ) -> Result<IdentityUser, IdentityError> {
        if self.clock.now() >= grant.expires {
            return Err(IdentityError::StaleGrant);
        }
        self.revalidate(&grant.actor).await
    }
    /// Invoke native origin/session-bound CSRF validation after current self verification.
    ///
    /// # Errors
    ///
    /// Propagates self-grant revalidation failures and native browser authorization errors.
    pub async fn protect_request<
        Browser: identity_rs::identity::axum::browser::BrowserRequestSecurity,
    >(
        &self,
        actor: &SelfGrant,
        request: &effect_server::Request,
        browser: &Browser,
    ) -> Result<ProtectedRequestGrant, IdentityError> {
        self.revalidate(actor).await?;
        browser
            .authorize(request.headers())
            .await
            .map_err(IdentityError::Policy)?;
        Ok(ProtectedRequestGrant {
            actor: actor.clone(),
            method: request.method().clone(),
            uri: request.uri().clone(),
        })
    }
    /// Invoke native origin/session-bound CSRF validation reusing the request-cached user
    /// when authority, clock, storage epoch, and native stamps remain valid.
    pub(crate) async fn protect_request_cached<
        Browser: identity_rs::identity::axum::browser::BrowserRequestSecurity,
    >(
        &self,
        actor: &SelfGrant,
        request: &effect_server::Request,
        browser: &Browser,
    ) -> Result<ProtectedRequestGrant, IdentityError> {
        if self.cached_request_user(request, actor, false)?.is_none() {
            let epoch_before = self.current_user_epoch();
            let user = self.revalidate(actor).await?;
            self.cache_request_user(request, user, epoch_before, false);
        }
        browser
            .authorize(request.headers())
            .await
            .map_err(IdentityError::Policy)?;
        Ok(ProtectedRequestGrant {
            actor: actor.clone(),
            method: request.method().clone(),
            uri: request.uri().clone(),
        })
    }
    /// Reject request-proof reuse at another target and revalidate actual native browser state.
    ///
    /// # Errors
    ///
    /// Rejects a different request target and propagates actor or native browser revalidation errors.
    pub async fn revalidate_protected<
        Browser: identity_rs::identity::axum::browser::BrowserRequestSecurity,
    >(
        &self,
        grant: &ProtectedRequestGrant,
        request: &effect_server::Request,
        browser: &Browser,
    ) -> Result<IdentityUser, IdentityError> {
        if grant.method != *request.method() || grant.uri != *request.uri() {
            return Err(IdentityError::Unauthorized);
        }
        let user = self.revalidate(&grant.actor).await?;
        browser
            .authorize(request.headers())
            .await
            .map_err(IdentityError::Policy)?;
        Ok(user)
    }
    /// Invoke the selected application decision before privately minting exact permission authority.
    ///
    /// # Errors
    ///
    /// Propagates actor revalidation and decision errors; rejects a denied or expired decision.
    pub async fn permission<F, Fut>(
        &self,
        actor: &SelfGrant,
        action: Arc<str>,
        resource: Arc<str>,
        decide: F,
    ) -> Result<PermissionGrant, IdentityError>
    where
        F: FnOnce(UserId, Arc<str>, Arc<str>) -> Fut,
        Fut: Future<Output = Result<PermissionDecision, IdentityError>>,
    {
        self.revalidate(actor).await?;
        let decision = decide(actor.user_id(), action.clone(), resource.clone()).await?;
        let now = self.clock.now();
        if !decision.allowed || decision.expires_at <= now {
            return Err(IdentityError::Unauthorized);
        }
        // Mathematical intersection of the authentication grant validity interval
        // `[issued, actor.expires)` and the authorization decision interval
        // `[now, decision.expires_at)`: the permission grant holds only while both remain valid.
        let expires = decision.expires_at.min(actor.0.expires);
        Ok(PermissionGrant {
            actor: actor.clone(),
            action,
            resource,
            revision: decision.revision,
            expires,
            target: decision.target,
            operation: decision.operation,
        })
    }
    /// Invoke the selected application decision after revalidating a fresh `RecentSelfGrant`
    /// before privately minting exact permission authority bounded by recent-grant expiry.
    ///
    /// # Errors
    ///
    /// Rejects expired/stale recent proof and denied or expired decisions; propagates backend errors.
    pub async fn permission_recent<F, Fut>(
        &self,
        recent: &RecentSelfGrant,
        action: Arc<str>,
        resource: Arc<str>,
        decide: F,
    ) -> Result<PermissionGrant, IdentityError>
    where
        F: FnOnce(UserId, Arc<str>, Arc<str>) -> Fut,
        Fut: Future<Output = Result<PermissionDecision, IdentityError>>,
    {
        self.revalidate_recent(recent).await?;
        let actor = recent.actor();
        let decision = decide(actor.user_id(), action.clone(), resource.clone()).await?;
        let now = self.clock.now();
        if !decision.allowed || decision.expires_at <= now {
            return Err(IdentityError::Unauthorized);
        }
        let expires = decision
            .expires_at
            .min(recent.expires)
            .min(actor.0.expires);
        Ok(PermissionGrant {
            actor: actor.clone(),
            action,
            resource,
            revision: decision.revision,
            expires,
            target: decision.target,
            operation: decision.operation,
        })
    }
    /// Revalidate actor/action/resource/current decision revision at the actual protected action.
    ///
    /// # Errors
    ///
    /// Rejects stale action, resource, revision, target, operation or expiry and propagates actor and decision errors.
    pub async fn revalidate_permission<F, Fut>(
        &self,
        grant: &PermissionGrant,
        action: &str,
        resource: &str,
        decide: F,
    ) -> Result<IdentityUser, IdentityError>
    where
        F: FnOnce(UserId, Arc<str>, Arc<str>) -> Fut,
        Fut: Future<Output = Result<PermissionDecision, IdentityError>>,
    {
        if action != grant.action.as_ref()
            || resource != grant.resource.as_ref()
            || self.clock.now() >= grant.expires
        {
            return Err(IdentityError::StaleGrant);
        }
        let user = self.revalidate(&grant.actor).await?;
        let decision = decide(user.id(), grant.action.clone(), grant.resource.clone()).await?;
        if !decision.allowed
            || decision.revision != grant.revision
            || decision.target != grant.target
            || decision.operation != grant.operation
            || decision.expires_at <= self.clock.now()
        {
            return Err(IdentityError::StaleGrant);
        }
        Ok(user)
    }
    /// Retain an approved query scope; each emitted record must revalidate its policy.
    ///
    /// # Errors
    ///
    /// Returns a wrong-configuration error when the permission belongs to another authority.
    pub fn scope(&self, permission: PermissionGrant) -> Result<ScopeGrant, IdentityError> {
        self.identity.check_live()?;
        permission.actor.0.authority.check_live()?;
        if !self.identity.same_identity(&permission.actor.0.authority) {
            return Err(IdentityError::WrongConfiguration);
        }
        Ok(ScopeGrant { permission })
    }
    /// Revalidate one emitted view without keeping a SQL transaction open for its client.
    ///
    /// # Errors
    ///
    /// Propagates permission revalidation, backend and decision errors for the retained scope.
    pub async fn revalidate_scope<F, Fut>(
        &self,
        scope: &ScopeGrant,
        decide: F,
    ) -> Result<IdentityUser, IdentityError>
    where
        F: FnOnce(UserId, Arc<str>, Arc<str>) -> Fut,
        Fut: Future<Output = Result<PermissionDecision, IdentityError>>,
    {
        self.revalidate_permission(
            &scope.permission,
            &scope.permission.action,
            &scope.permission.resource,
            decide,
        )
        .await
    }
    /// Bind approved role authority to the current stable ID/concurrency revision.
    ///
    /// # Errors
    ///
    /// Rejects foreign or incompatible role permission and propagates actor and role-load failures.
    pub async fn role(
        &self,
        permission: PermissionGrant,
        id: RoleId,
    ) -> Result<RoleGrant, IdentityError> {
        self.identity.check_live()?;
        permission.actor.0.authority.check_live()?;
        if !self.identity.same_identity(&permission.actor.0.authority) {
            return Err(IdentityError::WrongConfiguration);
        }
        if permission.target() != &PermissionTarget::Role(id) {
            return Err(IdentityError::Unauthorized);
        }
        self.revalidate(&permission.actor).await?;
        let role = self
            .load_role(&id)
            .await?
            .ok_or(IdentityError::Unauthorized)?;
        Ok(RoleGrant {
            permission,
            role: id,
            concurrency: role.concurrency_stamp().clone(),
        })
    }
    /// Revalidate selected permission and native role revision immediately before administration.
    ///
    /// # Errors
    ///
    /// Rejects incompatible operations or stale role versions and propagates permission and role-load failures.
    pub async fn revalidate_role<F, Fut>(
        &self,
        grant: &RoleGrant,
        operation: &PermissionOperation,
        decide: F,
    ) -> Result<identity_rs::identity::models::IdentityRole, IdentityError>
    where
        F: FnOnce(UserId, Arc<str>, Arc<str>) -> Fut,
        Fut: Future<Output = Result<PermissionDecision, IdentityError>>,
    {
        if grant.permission.operation() != operation {
            return Err(IdentityError::Unauthorized);
        }
        self.revalidate_permission(
            &grant.permission,
            &grant.permission.action,
            &grant.permission.resource,
            decide,
        )
        .await?;
        let role = self
            .load_role(&grant.role)
            .await?
            .ok_or(IdentityError::Unauthorized)?;
        if role.concurrency_stamp() != &grant.concurrency {
            return Err(IdentityError::StaleGrant);
        }
        Ok(role)
    }
    /// Mint owned pending authority only from native verified primary evidence.
    pub(crate) fn pending(
        &self,
        session: Arc<identity_rs::identity::SignInSession>,
    ) -> Result<PendingLoginGrant, IdentityError> {
        let authority = self
            .identity
            .try_clone()
            .map_err(|error| IdentityError::Admission(PreparedAdmissionError::Memory(error)))?;
        Ok(PendingLoginGrant {
            authority,
            session,
            expires: self
                .clock
                .now()
                .checked_add(self.policy.recent_lifetime)
                .ok_or(IdentityError::Configuration("pending expiry overflow"))?,
            external: None,
        })
    }
    /// Revalidate a pending owner/version before the native factor service consumes it.
    pub(crate) async fn validate_pending(
        &self,
        pending: &PendingLoginGrant,
    ) -> Result<(), IdentityError> {
        self.identity.check_live()?;
        pending.authority.check_live()?;
        if !self.identity.same_identity(&pending.authority) {
            return Err(IdentityError::WrongConfiguration);
        }
        if self.clock.now() >= pending.expires {
            return Err(IdentityError::StaleGrant);
        }
        let expected_user = pending.native()?.user();
        let user = self.load_user_cached(&expected_user.id()).await?;
        if user.security_stamp() != expected_user.security_stamp()
            || user.concurrency_stamp() != expected_user.concurrency_stamp()
        {
            return Err(IdentityError::StaleGrant);
        }
        Ok(())
    }
    /// Invoke the selected native external verifier before minting primary external authority.
    ///
    /// # Errors
    ///
    /// Propagates native verification errors and rejects unrepresentable grant expiry. Unverified evidence returns `Ok(None)`.
    pub async fn external<
        E: Sync + ?Sized,
        V: identity_rs::identity::external::ExternalIdentityVerifier<E>,
    >(
        &self,
        evidence: &E,
        verifier: &V,
    ) -> Result<Option<VerifiedExternalGrant>, IdentityError> {
        let proof =
            identity_rs::identity::external::VerifiedExternalIdentity::verify(evidence, verifier)
                .await
                .map_err(IdentityError::Native)?;
        let Some(evidence) = proof else {
            return Ok(None);
        };
        let authority = self
            .identity
            .try_clone()
            .map_err(|error| IdentityError::Admission(PreparedAdmissionError::Memory(error)))?;
        Ok(Some(VerifiedExternalGrant {
            authority,
            evidence,
            expires: self
                .clock
                .now()
                .checked_add(self.policy.recent_lifetime)
                .ok_or(IdentityError::Configuration("external expiry overflow"))?,
        }))
    }
    /// Recheck external proof ownership/freshness before native admission and factor handling.
    pub(crate) fn validate_external(
        &self,
        grant: &VerifiedExternalGrant,
    ) -> Result<(), IdentityError> {
        self.identity.check_live()?;
        grant.authority.check_live()?;
        if !self.identity.same_identity(&grant.authority) {
            return Err(IdentityError::WrongConfiguration);
        }
        if self.clock.now() >= grant.expires {
            return Err(IdentityError::StaleGrant);
        }
        Ok(())
    }
}

impl EnrollmentGrant {
    /// Bind a real native stored registration ceremony to privately minted recent authority.
    pub(crate) const fn new(
        recent: RecentSelfGrant,
        options: Arc<identity_rs::identity::passkeys::PublicKeyCredentialCreationOptions>,
    ) -> Self {
        Self { recent, options }
    }
    /// Borrow the underlying recent self grant for manager-backed enrollment revalidation.
    pub(crate) const fn recent(&self) -> &RecentSelfGrant {
        &self.recent
    }
}

/// Update a SHA-256 digest with a length-prefixed UTF-8 string so adjacent fields cannot collide.
fn hash_len_prefixed_str(hasher: &mut sha2::Sha256, value: &str) {
    use sha2::Digest;
    let len = u64::try_from(value.len()).unwrap_or(u64::MAX);
    hasher.update(len.to_le_bytes());
    hasher.update(value.as_bytes());
}

/// Hash user identity stamps, lockout state, sorted roles, and sorted claims into a revision UUID.
fn compute_authority_revision(
    user: &IdentityUser,
    role_names: &[String],
    sorted_user_claims: &[(String, String)],
    sorted_role_claims: &[(String, String, String)],
) -> uuid::Uuid {
    use sha2::{Digest, Sha256};

    let mut hasher = Sha256::new();
    hasher.update(b"effect_server_identity::authority_revision::v1");
    hasher.update(user.id().as_uuid().as_bytes());
    hash_len_prefixed_str(&mut hasher, user.security_stamp().as_str());
    hash_len_prefixed_str(&mut hasher, user.concurrency_stamp().as_str());
    hasher.update([u8::from(user.lockout_enabled())]);
    match user.lockout_end() {
        Some(end) => {
            hasher.update([1_u8]);
            hasher.update(end.unix_timestamp_nanos().to_le_bytes());
        }
        None => hasher.update([0_u8]),
    }
    hasher.update(
        u64::try_from(role_names.len())
            .unwrap_or(u64::MAX)
            .to_le_bytes(),
    );
    for role_name in role_names {
        hash_len_prefixed_str(&mut hasher, role_name);
    }
    hasher.update(
        u64::try_from(sorted_user_claims.len())
            .unwrap_or(u64::MAX)
            .to_le_bytes(),
    );
    for (claim_type, claim_value) in sorted_user_claims {
        hash_len_prefixed_str(&mut hasher, claim_type);
        hash_len_prefixed_str(&mut hasher, claim_value);
    }
    hasher.update(
        u64::try_from(sorted_role_claims.len())
            .unwrap_or(u64::MAX)
            .to_le_bytes(),
    );
    for (role_name, claim_type, claim_value) in sorted_role_claims {
        hash_len_prefixed_str(&mut hasher, role_name);
        hash_len_prefixed_str(&mut hasher, claim_type);
        hash_len_prefixed_str(&mut hasher, claim_value);
    }
    let digest = hasher.finalize();
    let mut revision_bytes = [0_u8; 16];
    if let Some(prefix) = digest.as_slice().get(..16) {
        revision_bytes.copy_from_slice(prefix);
    }
    uuid::Uuid::from_bytes(revision_bytes)
}

/// Build a full `ClaimsPrincipal` (including persisted `effect_identity_role_claims`) and compute
/// a deterministic SHA-256 authority `revision: Uuid` for `user`.
///
/// The revision digest hashes the user's stable ID, `security_stamp`, `concurrency_stamp`, lockout
/// state, sorted normalized role memberships, sorted direct user claims, and sorted role-attached
/// claims. Any concurrent revocation or mutation of roles, role claims, user claims, or security
/// stamps deterministically changes `revision`, enabling TOCTOU detection in
/// `IdentityAuthority::revalidate_permission`.
///
/// # Errors
///
/// Propagates storage or principal-construction failures from `backend` without masking outages as
/// empty claims.
pub async fn build_principal_with_role_claims_and_revision<B>(
    backend: &B,
    user: &IdentityUser,
    claims_options: &identity_rs::identity::principal::ClaimsIdentityOptions,
) -> Result<(identity_rs::identity::principal::ClaimsPrincipal, uuid::Uuid), IdentityError>
where
    B: NativeBackend
        + identity_rs::identity::store::UserClaimStore
        + identity_rs::identity::store::UserRoleStore
        + identity_rs::identity::store::RoleStore
        + identity_rs::identity::store::RoleClaimStore
        + Send
        + Sync,
{
    use identity_rs::identity::{
        error::DefaultIdentityErrorDescriber,
        models::{ClaimType, ClaimValue, IdentityClaim},
        principal::{
            APPLICATION_AUTHENTICATION_TYPE, ClaimsIdentity, ClaimsPrincipal,
            RoleClaimsPrincipalSource,
        },
    };

    let make_claim = |claim_type: &str, value: String| -> Result<IdentityClaim, IdentityError> {
        let default_err = || {
            IdentityError::Native(identity_rs::identity::IdentityResult::failed(vec![
                DefaultIdentityErrorDescriber::default_error(),
            ]))
        };
        Ok(IdentityClaim::new(
            ClaimType::parse(claim_type).map_err(|_| default_err())?,
            ClaimValue::parse(value).map_err(|_| default_err())?,
        ))
    };

    let user_claims = backend
        .get_user_claims(&user.id())
        .await
        .map_err(IdentityError::Store)?;
    let user_roles = backend
        .get_user_roles(&user.id())
        .await
        .map_err(IdentityError::Store)?;

    let mut role_names: Vec<String> = user_roles.into_iter().map(|r| r.to_string()).collect();
    role_names.sort();

    let role_source = crate::components::BackendRoleClaimsSource::new(backend);
    let mut identity = ClaimsIdentity::new(
        APPLICATION_AUTHENTICATION_TYPE,
        claims_options.user_name_claim_type.clone(),
        claims_options.role_claim_type.clone(),
    );
    identity.add_claim(make_claim(
        &claims_options.user_id_claim_type,
        user.id().to_string(),
    )?);
    if let Some(name) = user.user_name() {
        identity.add_claim(make_claim(
            &claims_options.user_name_claim_type,
            name.to_string(),
        )?);
    }
    if let Some(email) = user.email() {
        identity.add_claim(make_claim(
            &claims_options.email_claim_type,
            email.to_string(),
        )?);
    }
    identity.add_claim(make_claim(
        &claims_options.security_stamp_claim_type,
        user.security_stamp().as_str().to_owned(),
    )?);

    let mut sorted_user_claims: Vec<(String, String)> = user_claims
        .iter()
        .map(|claim| {
            (
                claim.claim_type().as_str().to_owned(),
                claim.claim_value().as_str().to_owned(),
            )
        })
        .collect();
    sorted_user_claims.sort();
    identity.add_claims(user_claims);

    let mut sorted_role_claims: Vec<(String, String, String)> = Vec::new();
    for role_name in &role_names {
        identity.add_claim(make_claim(&claims_options.role_claim_type, role_name.clone())?);
        let role_claims = role_source
            .get_claims_for_role_name(role_name)
            .await
            .map_err(IdentityError::Native)?;
        for claim in &role_claims {
            sorted_role_claims.push((
                role_name.clone(),
                claim.claim_type().as_str().to_owned(),
                claim.claim_value().as_str().to_owned(),
            ));
        }
        identity.add_claims(role_claims);
    }
    sorted_role_claims.sort();

    let revision =
        compute_authority_revision(user, &role_names, &sorted_user_claims, &sorted_role_claims);

    Ok((ClaimsPrincipal::new(identity), revision))
}

/// Evaluate a live DB-backed `RoleClaimAuthorizationPolicy` for `actor_id`.
///
/// Loads user claims, role memberships, and all `effect_identity_role_claims` and returns a
/// `PermissionDecision` carrying the deterministic SHA-256 authority `revision`.
///
/// Missing accounts fail closed (`allowed = false`, `revision = Uuid::nil()`).
///
/// # Errors
///
/// Propagates storage or principal-construction failures from `backend`.
pub async fn evaluate_actor_decision<B>(
    backend: &B,
    actor_id: UserId,
    policy: &identity_rs::identity::axum::RoleClaimAuthorizationPolicy,
    claims_options: &identity_rs::identity::principal::ClaimsIdentityOptions,
    target: PermissionTarget,
    operation: PermissionOperation,
    expires_at: OffsetDateTime,
) -> Result<PermissionDecision, IdentityError>
where
    B: NativeBackend
        + identity_rs::identity::store::UserClaimStore
        + identity_rs::identity::store::UserRoleStore
        + identity_rs::identity::store::RoleStore
        + identity_rs::identity::store::RoleClaimStore
        + Send
        + Sync,
{
    use identity_rs::identity::axum::{AuthorizationDecision, AuthorizationPolicy};

    let Some(user) = backend
        .find_user_by_id(&actor_id)
        .await
        .map_err(IdentityError::Store)?
    else {
        return Ok(PermissionDecision {
            allowed: false,
            revision: uuid::Uuid::nil(),
            expires_at,
            target,
            operation,
        });
    };
    let (principal, revision) =
        build_principal_with_role_claims_and_revision(backend, &user, claims_options).await?;
    let allowed = matches!(
        policy.authorize(Some(&principal)).await,
        AuthorizationDecision::Allowed
    );
    Ok(PermissionDecision {
        allowed,
        revision,
        expires_at,
        target,
        operation,
    })
}

/// Evaluate a live DB-backed `RoleClaimAuthorizationPolicy` for `actor_id` (loading user claims,
/// role memberships, and all `effect_identity_role_claims`), returning `true` only when allowed.
///
/// Missing accounts fail closed (`Ok(false)`).
///
/// # Errors
///
/// Propagates storage or principal-construction failures from `backend`.
pub async fn evaluate_actor_policy<B>(
    backend: &B,
    actor_id: UserId,
    policy: &identity_rs::identity::axum::RoleClaimAuthorizationPolicy,
    claims_options: &identity_rs::identity::principal::ClaimsIdentityOptions,
) -> Result<bool, IdentityError>
where
    B: NativeBackend
        + identity_rs::identity::store::UserClaimStore
        + identity_rs::identity::store::UserRoleStore
        + identity_rs::identity::store::RoleStore
        + identity_rs::identity::store::RoleClaimStore
        + Send
        + Sync,
{
    use identity_rs::identity::axum::{AuthorizationDecision, AuthorizationPolicy};

    let Some(user) = backend
        .find_user_by_id(&actor_id)
        .await
        .map_err(IdentityError::Store)?
    else {
        return Ok(false);
    };
    let (principal, _revision) =
        build_principal_with_role_claims_and_revision(backend, &user, claims_options).await?;
    Ok(matches!(
        policy.authorize(Some(&principal)).await,
        AuthorizationDecision::Allowed
    ))
}
