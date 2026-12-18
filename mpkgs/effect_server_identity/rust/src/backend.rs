//! Store-agnostic `MemoryNativeBackend` and bounded regional record storage.
//!
//! Backs in-memory consent, session, and durable request records with `RegionalRecordTable` inside
//! `REGION_ID_RECORDS` (retaining zeroed-on-drop `BufferLease`s directly with zero unbounded
//! `HashMap`s or heap-copied payloads), alongside the `sqlx-turso` prepared record codec.

use crate::keyring::RotatingTicketFormat;
use effect::memory::{
    Buffer, BufferLease, Bytes, FixedIndex, MemoryError, MetadataLock, PreparedMemory,
    RegionAllocator, RegionId, RegionalOwner, SlotPool,
};
use effect::{PreparedAdmissionError, effect_drop_guard};
use effect_server_identity::IdentityError;
use effect_server_identity::capabilities::{NativeBackend, StorageBound, StorageConfiguration};
use effect_server_identity::native::identity::StoreError;
use effect_server_identity::native::identity::models::{
    AuthTokenName, AuthTokenValue, AuthenticatorKey, ConcurrencyStamp, EmailAddress, IdentityClaim,
    IdentityRole, IdentityUser, LoginProvider, NewRole, NewUser, NormalizedEmailAddress,
    NormalizedUserName, PasskeyChallenge, PasskeyChallengePurpose, PasskeyChallengeState,
    PasskeyCredentialId, PhoneNumber, ProviderKey, RecoveryCode, RecoveryCodeHash, RoleId,
    RoleUpdate, UserId, UserLoginInfo, UserPasskeyInfo, UserUpdate,
};
use effect_server_identity::native::identity::store::{
    BrowserContext, BrowserContextStore, MemoryBrowserContextStore, MemoryIdentityStore,
    PasskeyChallengeStore, QueryableRoleStore, QueryableUserStore, RoleClaimStore, RolePage,
    RoleStore, UserAuthenticationTokenStore, UserAuthenticatorKeyStore, UserClaimStore,
    UserEmailStore, UserLockoutStore, UserLoginStore, UserPage, UserPasskeyStore,
    UserPhoneNumberStore, UserRoleStore, UserStore, UserTwoFactorRecoveryCodeStore,
    UserTwoFactorStore,
};
use effect_server_identity::native::identity::ticket::{
    AuthenticationTicket, AuthenticationTicketFormat,
};
use effect_server_identity::services::{
    AcceptedDocument, AccountSnapshot, AccountSnapshotMetadata, AccountSnapshots, ConsentStore,
    DurableRequests, RequestDomain, StoredSessions, VersionedDocument, VersionedSnapshot,
};
use mojo_effect_bridge::allocator::regional_owner_in;
use std::alloc::Layout;
use std::num::{NonZeroU16, NonZeroUsize};
use time::OffsetDateTime;
use uuid::Uuid;

// ---------------------------------------------------------------------------
// Bounded Regional Record Storage (Retains `BufferLease` Directly, Zeroed on Drop)
// ---------------------------------------------------------------------------

const DOMAIN_CONSENT: u8 = 0;
const DOMAIN_SESSION: u8 = 1;
const DOMAIN_DELIVERY: u8 = 2;
const DOMAIN_NOTIFICATION: u8 = 3;
const DOMAIN_JOB: u8 = 4;

type RecordKey = (u8, UserId, Uuid);

fn scrub_record_lease(mut lease: BufferLease<'static>) {
    lease.clear_zeroed();
}

/// Exclusive regional byte lease guarded by `effect_drop_guard!` so its full backing slab is
/// scrubbed via `clear_zeroed()` on drop (ZERO manual `impl Drop`).
struct ZeroedRecordLease(core::mem::DropGuard<BufferLease<'static>, fn(BufferLease<'static>)>);

impl ZeroedRecordLease {
    fn new(lease: BufferLease<'static>) -> Self {
        Self(effect_drop_guard! {
            value: lease,
            cleanup: scrub_record_lease as fn(BufferLease<'static>),
        })
    }

    fn as_slice(&self) -> &[u8] {
        self.0.as_slice()
    }

    fn capacity_bytes(&self) -> usize {
        self.0.capacity().get()
    }

    fn replace_bytes(&mut self, bytes: &[u8]) -> Result<(), MemoryError> {
        let cap = self.capacity_bytes();
        if bytes.len() > cap {
            return Err(MemoryError::ValueTooLarge {
                requested: Bytes::new(bytes.len()),
                capacity: Bytes::new(cap),
            });
        }
        self.0.clear_zeroed();
        self.0.extend_from_slice(bytes)
    }
}

struct RegionalDocRow {
    revision: Uuid,
    expires_at: Option<OffsetDateTime>,
    buffer: ZeroedRecordLease,
}

type RecordIndex = MetadataLock<FixedIndex<'static, RecordKey, RegionalDocRow>>;
type RecordIndexOwner = RegionalOwner<RecordIndex, RegionAllocator<'static>>;

/// Bounded regional record table residing strictly inside `REGION_ID_RECORDS`.
///
/// Retains checked-out `BufferLease`s directly inside `FixedIndex` (zero global-heap `HashMap`,
/// zero `.to_vec()` storage copies) and scrubs every buffer via `clear_zeroed()` on overwrite,
/// revocation, or table teardown.
pub struct RegionalRecordTable {
    // Declared before `buffers` so every `ZeroedRecordLease` drops & scrubs before the pool drops.
    rows: RecordIndexOwner,
    buffers: SlotPool<'static, Buffer<'static>>,
}

impl RegionalRecordTable {
    /// Exact `RegionalOwner` layout for demand calculation.
    #[must_use]
    pub const fn owner_layout() -> Layout {
        RecordIndexOwner::layout()
    }

    /// Exact backing array layout for `FixedIndex` demand calculation.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if `capacity` overflows layout arithmetic.
    pub fn index_array_layout(capacity: usize) -> Result<Layout, MemoryError> {
        Layout::array::<(RecordKey, RegionalDocRow)>(capacity)
            .map_err(|_| MemoryError::InvalidLayout)
    }

    /// Prepare a bounded regional record table with `slots` zeroed-on-drop buffers of `bytes_each`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if `region` cannot accommodate the pool or index.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        slots: NonZeroUsize,
        bytes_each: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        let buffers = memory.buffers(region, slots.get(), Bytes::new(bytes_each.get()))?;
        let index = FixedIndex::prepare(memory.allocator(region)?, slots.get())?;
        let rows = regional_owner_in(MetadataLock::new(index), memory.allocator(region)?)?;
        Ok(Self { rows, buffers })
    }

    /// Retain a shared regional handle to this record table (zero global-heap `Arc`).
    ///
    /// # Errors
    /// Propagates `MemoryError::OwnerLimit` if owner retention fails.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            rows: self.rows.try_clone()?,
            buffers: self.buffers.try_clone()?,
        })
    }

    /// Remove an entry if present, scrubbing its backing buffer via `clear_zeroed()`.
    #[must_use]
    pub fn remove_key(&self, domain: u8, owner: UserId, id: Uuid) -> bool {
        let removed = self.rows.with(|rows| rows.remove(&(domain, owner, id)));
        let existed = removed.is_some();
        drop(removed);
        existed
    }

    /// Store or replace a record directly inside a regional `BufferLease` (updating in place when
    /// the key already exists so updates never require an extra slot).
    ///
    /// # Errors
    /// Propagates `MemoryError` if the payload exceeds `bytes_each` or no slot is free.
    pub fn upsert_bytes(
        &self,
        domain: u8,
        owner: UserId,
        id: Uuid,
        expires_at: Option<OffsetDateTime>,
        bytes: &[u8],
    ) -> Result<Uuid, MemoryError> {
        let rev = Uuid::new_v4();
        let key = (domain, owner, id);
        let updated = self.rows.with(|rows| {
            rows.get_mut(&key).map(|existing| {
                existing.buffer.replace_bytes(bytes)?;
                existing.revision = rev;
                existing.expires_at = expires_at;
                Ok::<Uuid, MemoryError>(rev)
            })
        });
        if let Some(res) = updated {
            return res;
        }
        let mut lease = ZeroedRecordLease::new(self.buffers.checkout()?);
        lease.replace_bytes(bytes)?;
        let row = RegionalDocRow {
            revision: rev,
            expires_at,
            buffer: lease,
        };
        let insert_res = self.rows.with(|rows| {
            if let Some(existing) = rows.get_mut(&key) {
                let replace_res = existing.buffer.replace_bytes(bytes);
                if replace_res.is_ok() {
                    existing.revision = rev;
                    existing.expires_at = expires_at;
                }
                return (replace_res.map(|()| rev), Some(row));
            }
            match rows.insert(key, row) {
                Ok(replaced) => (Ok(rev), replaced),
                Err((_k, returned)) => (Err(MemoryError::NoSlot), Some(returned)),
            }
        });
        drop(insert_res.1);
        insert_res.0
    }

    fn write_conditional(
        &self,
        domain: u8,
        owner: UserId,
        id: Uuid,
        expected: Option<Uuid>,
        expires_at: Option<OffsetDateTime>,
        bytes: &[u8],
    ) -> Result<Uuid, IdentityError> {
        let key = (domain, owner, id);
        if let Some(exp) = expected {
            return self.rows.with(|rows| {
                let Some(existing) = rows.get_mut(&key) else {
                    return Err(IdentityError::Store(StoreError::TransactionConflict));
                };
                if existing.revision != exp {
                    return Err(IdentityError::Store(StoreError::TransactionConflict));
                }
                existing
                    .buffer
                    .replace_bytes(bytes)
                    .map_err(|err| IdentityError::Admission(PreparedAdmissionError::Memory(err)))?;
                let rev = Uuid::new_v4();
                existing.revision = rev;
                existing.expires_at = expires_at;
                Ok(rev)
            });
        }
        let already_exists = self.rows.with(|rows| rows.get(&key).is_some());
        if already_exists {
            return Err(IdentityError::Store(StoreError::TransactionConflict));
        }
        let mut lease = ZeroedRecordLease::new(
            self.buffers
                .checkout()
                .map_err(|err| IdentityError::Admission(PreparedAdmissionError::Memory(err)))?,
        );
        lease
            .replace_bytes(bytes)
            .map_err(|err| IdentityError::Admission(PreparedAdmissionError::Memory(err)))?;
        let rev = Uuid::new_v4();
        let row = RegionalDocRow {
            revision: rev,
            expires_at,
            buffer: lease,
        };
        let (outcome, leftover) = self.rows.with(|rows| {
            if rows.get(&key).is_some() {
                return (
                    Err(IdentityError::Store(StoreError::TransactionConflict)),
                    Some(row),
                );
            }
            match rows.insert(key, row) {
                Ok(replaced) => (Ok(rev), replaced),
                Err((_k, returned)) => (
                    Err(IdentityError::Admission(PreparedAdmissionError::Memory(
                        MemoryError::NoSlot,
                    ))),
                    Some(returned),
                ),
            }
        });
        drop(leftover);
        outcome
    }

    fn with_live_row<R>(
        &self,
        domain: u8,
        owner: UserId,
        id: Uuid,
        now: OffsetDateTime,
        f: impl FnOnce(Uuid, Option<OffsetDateTime>, &[u8]) -> Result<R, IdentityError>,
    ) -> Result<Option<R>, IdentityError> {
        self.rows.with(|rows| {
            let Some(row) = rows.get(&(domain, owner, id)) else {
                return Ok(None);
            };
            if row.expires_at.is_some_and(|exp| exp <= now) {
                return Ok(None);
            }
            f(row.revision, row.expires_at, row.buffer.as_slice()).map(Some)
        })
    }

    fn revoke_expected(&self, domain: u8, owner: UserId, id: Uuid, expected: Uuid) -> bool {
        let removed = self.rows.with(|rows| {
            let key = (domain, owner, id);
            let matches = rows.get(&key).is_some_and(|row| row.revision == expected);
            if matches { rows.remove(&key) } else { None }
        });
        let matched = removed.is_some();
        // Dropping the removed `RegionalDocRow` runs `ZeroedRecordLease::drop` -> `clear_zeroed()`.
        drop(removed);
        matched
    }
}

// ---------------------------------------------------------------------------
// Store-Agnostic `MemoryNativeBackend`
// ---------------------------------------------------------------------------

/// Store-agnostic native backend backed by in-memory identity and browser-context stores.
///
/// Retains a unique `StorageConfiguration` fence and explicit UTC clock.
#[derive(Clone)]
pub struct MemoryNativeBackend {
    store: MemoryIdentityStore,
    browser: MemoryBrowserContextStore,
    configuration: StorageConfiguration,
    utc_now: fn() -> OffsetDateTime,
}

impl MemoryNativeBackend {
    #[must_use]
    pub fn new(utc_now: fn() -> OffsetDateTime) -> Self {
        Self {
            store: MemoryIdentityStore::new(),
            browser: MemoryBrowserContextStore::new(),
            configuration: StorageConfiguration::new(),
            utc_now,
        }
    }
}

impl NativeBackend for MemoryNativeBackend {
    fn configuration(&self) -> StorageConfiguration {
        self.configuration.clone()
    }

    fn scoped(&self) -> Self {
        self.clone()
    }

    fn capture_outcome<A>(&self, result: Result<A, IdentityError>) -> Result<A, IdentityError> {
        result
    }

    fn utc_clock(&self) -> Option<fn() -> OffsetDateTime> {
        Some(self.utc_now)
    }

    fn role_claims_for_name(
        &self,
        role_name: &str,
    ) -> impl std::future::Future<
        Output = Result<
            Vec<IdentityClaim>,
            effect_server_identity::native::identity::IdentityResult,
        >,
    > + Send {
        use effect_server_identity::BackendRoleClaimsSource;
        use effect_server_identity::native::identity::principal::RoleClaimsPrincipalSource;

        let backend = self.clone();
        let role_name = role_name.to_owned();
        async move {
            let source = BackendRoleClaimsSource::new(&backend);
            source.get_claims_for_role_name(&role_name).await
        }
    }
}

impl StorageBound for MemoryNativeBackend {
    fn belongs_to(&self, configuration: &StorageConfiguration) -> bool {
        self.configuration.same_configuration(configuration)
    }
}

impl BrowserContextStore for MemoryNativeBackend {
    async fn create_browser_context(
        &self,
        context: BrowserContext,
        now: OffsetDateTime,
        capacity: usize,
    ) -> Result<(), StoreError> {
        self.browser
            .create_browser_context(context, now, capacity)
            .await
    }

    async fn find_browser_context(
        &self,
        id: Uuid,
        now: OffsetDateTime,
    ) -> Result<Option<BrowserContext>, StoreError> {
        self.browser.find_browser_context(id, now).await
    }

    async fn replace_browser_pending_authentication(
        &self,
        id: Uuid,
        expected_token: &AuthTokenValue,
        expected_pending: Option<&AuthTokenValue>,
        value: Option<AuthTokenValue>,
        now: OffsetDateTime,
    ) -> Result<bool, StoreError> {
        self.browser
            .replace_browser_pending_authentication(
                id,
                expected_token,
                expected_pending,
                value,
                now,
            )
            .await
    }

    async fn remove_browser_context(&self, id: Uuid) -> Result<(), StoreError> {
        self.browser.remove_browser_context(id).await
    }

    async fn remove_expired_browser_contexts(
        &self,
        now: OffsetDateTime,
    ) -> Result<usize, StoreError> {
        self.browser.remove_expired_browser_contexts(now).await
    }
}

impl UserStore for MemoryNativeBackend {
    async fn create_user(&self, user: NewUser) -> Result<IdentityUser, StoreError> {
        self.store.create_user(user).await
    }

    async fn update_user(&self, user: UserUpdate) -> Result<IdentityUser, StoreError> {
        self.store.update_user(user).await
    }

    async fn delete_user(&self, id: &UserId) -> Result<(), StoreError> {
        self.store.delete_user(id).await
    }

    async fn find_user_by_id(&self, id: &UserId) -> Result<Option<IdentityUser>, StoreError> {
        self.store.find_user_by_id(id).await
    }

    async fn find_user_by_normalized_name(
        &self,
        normalized_user_name: &NormalizedUserName,
    ) -> Result<Option<IdentityUser>, StoreError> {
        self.store
            .find_user_by_normalized_name(normalized_user_name)
            .await
    }

    async fn find_user_by_normalized_email_for_validation(
        &self,
        normalized_email: &NormalizedEmailAddress,
    ) -> Result<Option<IdentityUser>, StoreError> {
        self.store
            .find_user_by_normalized_email_for_validation(normalized_email)
            .await
    }
}

impl UserEmailStore for MemoryNativeBackend {
    async fn get_email(&self, id: &UserId) -> Result<Option<EmailAddress>, StoreError> {
        self.store.get_email(id).await
    }

    async fn set_email(
        &self,
        id: &UserId,
        email: Option<EmailAddress>,
    ) -> Result<IdentityUser, StoreError> {
        self.store.set_email(id, email).await
    }

    async fn get_normalized_email(
        &self,
        id: &UserId,
    ) -> Result<Option<NormalizedEmailAddress>, StoreError> {
        self.store.get_normalized_email(id).await
    }

    async fn find_user_by_normalized_email(
        &self,
        normalized_email: &NormalizedEmailAddress,
    ) -> Result<Option<IdentityUser>, StoreError> {
        self.store
            .find_user_by_normalized_email(normalized_email)
            .await
    }

    async fn set_normalized_email(
        &self,
        id: &UserId,
        normalized_email: Option<NormalizedEmailAddress>,
    ) -> Result<IdentityUser, StoreError> {
        self.store.set_normalized_email(id, normalized_email).await
    }

    async fn get_email_confirmed(&self, id: &UserId) -> Result<bool, StoreError> {
        self.store.get_email_confirmed(id).await
    }

    async fn set_email_confirmed(
        &self,
        id: &UserId,
        confirmed: bool,
    ) -> Result<IdentityUser, StoreError> {
        self.store.set_email_confirmed(id, confirmed).await
    }
}

impl UserPhoneNumberStore for MemoryNativeBackend {
    async fn get_phone_number(&self, id: &UserId) -> Result<Option<PhoneNumber>, StoreError> {
        self.store.get_phone_number(id).await
    }

    async fn set_phone_number(
        &self,
        id: &UserId,
        phone_number: Option<PhoneNumber>,
    ) -> Result<IdentityUser, StoreError> {
        self.store.set_phone_number(id, phone_number).await
    }

    async fn get_phone_number_confirmed(&self, id: &UserId) -> Result<bool, StoreError> {
        self.store.get_phone_number_confirmed(id).await
    }

    async fn set_phone_number_confirmed(
        &self,
        id: &UserId,
        confirmed: bool,
    ) -> Result<IdentityUser, StoreError> {
        self.store.set_phone_number_confirmed(id, confirmed).await
    }
}

impl UserLockoutStore for MemoryNativeBackend {
    async fn get_lockout_end_date(
        &self,
        id: &UserId,
    ) -> Result<Option<OffsetDateTime>, StoreError> {
        self.store.get_lockout_end_date(id).await
    }

    async fn set_lockout_end_date(
        &self,
        id: &UserId,
        lockout_end: Option<OffsetDateTime>,
    ) -> Result<IdentityUser, StoreError> {
        self.store.set_lockout_end_date(id, lockout_end).await
    }

    async fn increment_access_failed_count(&self, id: &UserId) -> Result<u32, StoreError> {
        self.store.increment_access_failed_count(id).await
    }

    async fn reset_access_failed_count(&self, id: &UserId) -> Result<IdentityUser, StoreError> {
        self.store.reset_access_failed_count(id).await
    }

    async fn get_access_failed_count(&self, id: &UserId) -> Result<u32, StoreError> {
        self.store.get_access_failed_count(id).await
    }

    async fn get_lockout_enabled(&self, id: &UserId) -> Result<bool, StoreError> {
        self.store.get_lockout_enabled(id).await
    }

    async fn set_lockout_enabled(
        &self,
        id: &UserId,
        enabled: bool,
    ) -> Result<IdentityUser, StoreError> {
        self.store.set_lockout_enabled(id, enabled).await
    }
}

impl UserClaimStore for MemoryNativeBackend {
    async fn get_user_claims(&self, id: &UserId) -> Result<Vec<IdentityClaim>, StoreError> {
        self.store.get_user_claims(id).await
    }

    async fn add_user_claims(
        &self,
        id: &UserId,
        claims: Vec<IdentityClaim>,
    ) -> Result<(), StoreError> {
        self.store.add_user_claims(id, claims).await
    }

    async fn replace_user_claim(
        &self,
        id: &UserId,
        claim: &IdentityClaim,
        new_claim: IdentityClaim,
    ) -> Result<(), StoreError> {
        self.store.replace_user_claim(id, claim, new_claim).await
    }

    async fn remove_user_claims(
        &self,
        id: &UserId,
        claims: &[IdentityClaim],
    ) -> Result<(), StoreError> {
        self.store.remove_user_claims(id, claims).await
    }

    async fn get_users_for_claim_page(
        &self,
        claim: &IdentityClaim,
        after: Option<UserId>,
        limit: NonZeroU16,
    ) -> Result<UserPage, StoreError> {
        self.store
            .get_users_for_claim_page(claim, after, limit)
            .await
    }
}

impl UserRoleStore for MemoryNativeBackend {
    async fn add_user_to_role(
        &self,
        id: &UserId,
        normalized_role_name: NormalizedUserName,
    ) -> Result<(), StoreError> {
        self.store.add_user_to_role(id, normalized_role_name).await
    }

    async fn remove_user_from_role(
        &self,
        id: &UserId,
        normalized_role_name: &NormalizedUserName,
    ) -> Result<(), StoreError> {
        self.store
            .remove_user_from_role(id, normalized_role_name)
            .await
    }

    async fn get_user_roles(&self, id: &UserId) -> Result<Vec<NormalizedUserName>, StoreError> {
        self.store.get_user_roles(id).await
    }

    async fn is_user_in_role(
        &self,
        id: &UserId,
        normalized_role_name: &NormalizedUserName,
    ) -> Result<bool, StoreError> {
        self.store.is_user_in_role(id, normalized_role_name).await
    }

    async fn get_users_in_role_page(
        &self,
        normalized_role_name: &NormalizedUserName,
        after: Option<UserId>,
        limit: NonZeroU16,
    ) -> Result<UserPage, StoreError> {
        self.store
            .get_users_in_role_page(normalized_role_name, after, limit)
            .await
    }
}

impl UserLoginStore for MemoryNativeBackend {
    async fn add_user_login(&self, id: &UserId, login: UserLoginInfo) -> Result<(), StoreError> {
        self.store.add_user_login(id, login).await
    }

    async fn remove_user_login(
        &self,
        id: &UserId,
        login_provider: &LoginProvider,
        provider_key: &ProviderKey,
    ) -> Result<(), StoreError> {
        self.store
            .remove_user_login(id, login_provider, provider_key)
            .await
    }

    async fn get_user_logins(&self, id: &UserId) -> Result<Vec<UserLoginInfo>, StoreError> {
        self.store.get_user_logins(id).await
    }

    async fn find_user_by_login(
        &self,
        login_provider: &LoginProvider,
        provider_key: &ProviderKey,
    ) -> Result<Option<IdentityUser>, StoreError> {
        self.store
            .find_user_by_login(login_provider, provider_key)
            .await
    }
}

impl UserAuthenticationTokenStore for MemoryNativeBackend {
    async fn set_authentication_token(
        &self,
        id: &UserId,
        login_provider: LoginProvider,
        name: AuthTokenName,
        value: Option<AuthTokenValue>,
    ) -> Result<(), StoreError> {
        self.store
            .set_authentication_token(id, login_provider, name, value)
            .await
    }

    async fn get_authentication_token(
        &self,
        id: &UserId,
        login_provider: &LoginProvider,
        name: &AuthTokenName,
    ) -> Result<Option<AuthTokenValue>, StoreError> {
        self.store
            .get_authentication_token(id, login_provider, name)
            .await
    }

    async fn replace_authentication_token_if_matches(
        &self,
        id: &UserId,
        login_provider: &LoginProvider,
        name: &AuthTokenName,
        expected: &AuthTokenValue,
        replacement: AuthTokenValue,
    ) -> Result<bool, StoreError> {
        self.store
            .replace_authentication_token_if_matches(
                id,
                login_provider,
                name,
                expected,
                replacement,
            )
            .await
    }

    async fn remove_authentication_token(
        &self,
        id: &UserId,
        login_provider: &LoginProvider,
        name: &AuthTokenName,
    ) -> Result<(), StoreError> {
        self.store
            .remove_authentication_token(id, login_provider, name)
            .await
    }
}

impl UserAuthenticatorKeyStore for MemoryNativeBackend {
    async fn set_authenticator_key(
        &self,
        id: &UserId,
        key: AuthenticatorKey,
    ) -> Result<(), StoreError> {
        self.store.set_authenticator_key(id, key).await
    }

    async fn get_authenticator_key(
        &self,
        id: &UserId,
    ) -> Result<Option<AuthenticatorKey>, StoreError> {
        self.store.get_authenticator_key(id).await
    }

    async fn reset_authenticator_key(&self, id: &UserId) -> Result<(), StoreError> {
        self.store.reset_authenticator_key(id).await
    }
}

impl UserTwoFactorStore for MemoryNativeBackend {
    async fn get_two_factor_enabled(&self, id: &UserId) -> Result<bool, StoreError> {
        self.store.get_two_factor_enabled(id).await
    }

    async fn set_two_factor_enabled(
        &self,
        id: &UserId,
        enabled: bool,
    ) -> Result<IdentityUser, StoreError> {
        self.store.set_two_factor_enabled(id, enabled).await
    }
}

impl UserTwoFactorRecoveryCodeStore for MemoryNativeBackend {
    async fn replace_recovery_codes(
        &self,
        id: &UserId,
        codes: Vec<RecoveryCodeHash>,
    ) -> Result<(), StoreError> {
        self.store.replace_recovery_codes(id, codes).await
    }

    async fn redeem_recovery_code(
        &self,
        id: &UserId,
        code: &RecoveryCode,
    ) -> Result<bool, StoreError> {
        self.store.redeem_recovery_code(id, code).await
    }

    async fn count_recovery_codes(&self, id: &UserId) -> Result<usize, StoreError> {
        self.store.count_recovery_codes(id).await
    }
}

impl UserPasskeyStore for MemoryNativeBackend {
    async fn add_or_update_passkey(
        &self,
        id: &UserId,
        passkey: UserPasskeyInfo,
    ) -> Result<(), StoreError> {
        self.store.add_or_update_passkey(id, passkey).await
    }

    async fn update_passkey_if_matches(
        &self,
        id: &UserId,
        expected: &UserPasskeyInfo,
        updated: UserPasskeyInfo,
    ) -> Result<bool, StoreError> {
        self.store
            .update_passkey_if_matches(id, expected, updated)
            .await
    }

    async fn get_passkeys(&self, id: &UserId) -> Result<Vec<UserPasskeyInfo>, StoreError> {
        self.store.get_passkeys(id).await
    }

    async fn get_passkey(
        &self,
        id: &UserId,
        credential_id: &PasskeyCredentialId,
    ) -> Result<Option<UserPasskeyInfo>, StoreError> {
        self.store.get_passkey(id, credential_id).await
    }

    async fn find_user_by_passkey_credential_id(
        &self,
        credential_id: &PasskeyCredentialId,
    ) -> Result<Option<IdentityUser>, StoreError> {
        self.store
            .find_user_by_passkey_credential_id(credential_id)
            .await
    }

    async fn remove_passkey(
        &self,
        id: &UserId,
        credential_id: &PasskeyCredentialId,
    ) -> Result<(), StoreError> {
        self.store.remove_passkey(id, credential_id).await
    }
}

impl PasskeyChallengeStore for MemoryNativeBackend {
    async fn store_passkey_challenge(
        &self,
        challenge: PasskeyChallengeState,
    ) -> Result<(), StoreError> {
        self.store.store_passkey_challenge(challenge).await
    }

    async fn take_passkey_challenge(
        &self,
        challenge: &PasskeyChallenge,
        purpose: PasskeyChallengePurpose,
        now: OffsetDateTime,
    ) -> Result<Option<PasskeyChallengeState>, StoreError> {
        self.store
            .take_passkey_challenge(challenge, purpose, now)
            .await
    }

    async fn remove_expired_passkey_challenges(
        &self,
        now: OffsetDateTime,
    ) -> Result<(), StoreError> {
        self.store.remove_expired_passkey_challenges(now).await
    }
}

impl QueryableUserStore for MemoryNativeBackend {
    async fn list_users_page(
        &self,
        after: Option<UserId>,
        limit: NonZeroU16,
    ) -> Result<UserPage, StoreError> {
        self.store.list_users_page(after, limit).await
    }
}

impl RoleStore for MemoryNativeBackend {
    async fn create_role(&self, role: NewRole) -> Result<IdentityRole, StoreError> {
        self.store.create_role(role).await
    }

    async fn update_role(&self, role: RoleUpdate) -> Result<IdentityRole, StoreError> {
        self.store.update_role(role).await
    }

    async fn delete_role(&self, id: &RoleId) -> Result<(), StoreError> {
        self.store.delete_role(id).await
    }

    async fn find_role_by_id(&self, id: &RoleId) -> Result<Option<IdentityRole>, StoreError> {
        self.store.find_role_by_id(id).await
    }

    async fn find_role_by_normalized_name(
        &self,
        normalized_role_name: &NormalizedUserName,
    ) -> Result<Option<IdentityRole>, StoreError> {
        self.store
            .find_role_by_normalized_name(normalized_role_name)
            .await
    }
}

impl RoleClaimStore for MemoryNativeBackend {
    async fn get_role_claims(&self, id: &RoleId) -> Result<Vec<IdentityClaim>, StoreError> {
        self.store.get_role_claims(id).await
    }

    async fn add_role_claim(&self, id: &RoleId, claim: IdentityClaim) -> Result<(), StoreError> {
        self.store.add_role_claim(id, claim).await
    }

    async fn remove_role_claim(
        &self,
        id: &RoleId,
        claim: &IdentityClaim,
    ) -> Result<(), StoreError> {
        self.store.remove_role_claim(id, claim).await
    }
}

impl QueryableRoleStore for MemoryNativeBackend {
    async fn list_roles_page(
        &self,
        after: Option<RoleId>,
        limit: NonZeroU16,
    ) -> Result<RolePage, StoreError> {
        self.store.list_roles_page(after, limit).await
    }
}

// ---------------------------------------------------------------------------
// Store-Agnostic Regional Extension Capabilities (Consent, Sessions, Snapshots, Requests)
// ---------------------------------------------------------------------------

/// Regional `ConsentStore` retaining zeroed-on-drop `BufferLease`s directly in `REGION_ID_RECORDS`.
pub struct MemoryConsentStore {
    configuration: StorageConfiguration,
    table: RegionalRecordTable,
}

impl MemoryConsentStore {
    #[must_use]
    pub const fn new(configuration: StorageConfiguration, table: RegionalRecordTable) -> Self {
        Self {
            configuration,
            table,
        }
    }
}

impl StorageBound for MemoryConsentStore {
    fn belongs_to(&self, configuration: &StorageConfiguration) -> bool {
        self.configuration.same_configuration(configuration)
    }
}

impl ConsentStore for MemoryConsentStore {
    type Document = Vec<u8>;

    #[allow(clippy::unused_async_trait_impl)]
    async fn read(
        &self,
        owner: UserId,
        key: Uuid,
        now: OffsetDateTime,
    ) -> Result<Option<VersionedDocument<Vec<u8>>>, IdentityError> {
        self.table
            .with_live_row(DOMAIN_CONSENT, owner, key, now, |rev, exp, bytes| {
                Ok(VersionedDocument {
                    id: key,
                    revision: rev,
                    expires_at: exp,
                    value: bytes.to_vec(),
                })
            })
    }

    #[allow(clippy::unused_async_trait_impl)]
    async fn write(
        &self,
        owner: UserId,
        key: Uuid,
        expected: Option<Uuid>,
        expires_at: Option<OffsetDateTime>,
        value: Vec<u8>,
    ) -> Result<Uuid, IdentityError> {
        self.table
            .write_conditional(DOMAIN_CONSENT, owner, key, expected, expires_at, &value)
    }
}

/// Regional `StoredSessions` protecting tickets via `RotatingTicketFormat` and retaining the
/// protected bytes directly in zeroed-on-drop `BufferLease`s inside `REGION_ID_RECORDS`.
pub struct MemorySessionStore {
    configuration: StorageConfiguration,
    format: RotatingTicketFormat,
    table: RegionalRecordTable,
}

impl MemorySessionStore {
    #[must_use]
    pub const fn new(
        configuration: StorageConfiguration,
        format: RotatingTicketFormat,
        table: RegionalRecordTable,
    ) -> Self {
        Self {
            configuration,
            format,
            table,
        }
    }
}

impl StorageBound for MemorySessionStore {
    fn belongs_to(&self, configuration: &StorageConfiguration) -> bool {
        self.configuration.same_configuration(configuration)
    }
}

impl StoredSessions for MemorySessionStore {
    async fn store<'a>(
        &'a self,
        owner: UserId,
        id: Uuid,
        expires_at: OffsetDateTime,
        ticket: &'a AuthenticationTicket,
    ) -> Result<Uuid, IdentityError> {
        let protected = self
            .format
            .protect(ticket)
            .await
            .map_err(IdentityError::Ticket)?;
        self.table
            .upsert_bytes(
                DOMAIN_SESSION,
                owner,
                id,
                Some(expires_at),
                protected.as_bytes(),
            )
            .map_err(|err| IdentityError::Admission(PreparedAdmissionError::Memory(err)))
    }

    async fn load(
        &self,
        owner: UserId,
        id: Uuid,
        now: OffsetDateTime,
    ) -> Result<Option<AuthenticationTicket>, IdentityError> {
        let protected =
            self.table
                .with_live_row(DOMAIN_SESSION, owner, id, now, |_rev, _exp, bytes| {
                    core::str::from_utf8(bytes)
                        .map(str::to_owned)
                        .map_err(|_| IdentityError::Store(StoreError::CorruptStoredData))
                })?;
        let Some(protected) = protected else {
            return Ok(None);
        };
        self.format
            .unprotect(&protected)
            .await
            .map_err(IdentityError::Ticket)
    }

    #[allow(clippy::unused_async_trait_impl)]
    async fn revoke(&self, owner: UserId, id: Uuid, expected: Uuid) -> Result<bool, IdentityError> {
        Ok(self
            .table
            .revoke_expected(DOMAIN_SESSION, owner, id, expected))
    }
}

/// Memory-backed atomic `AccountSnapshots`.
pub struct MemoryAccountSnapshot(pub IdentityUser);

impl AccountSnapshotMetadata for MemoryAccountSnapshot {
    fn metadata(&self) -> &IdentityUser {
        &self.0
    }
}

#[derive(Clone)]
pub struct MemoryAccountSnapshots {
    backend: MemoryNativeBackend,
}

impl MemoryAccountSnapshots {
    #[must_use]
    pub const fn new(backend: MemoryNativeBackend) -> Self {
        Self { backend }
    }
}

impl StorageBound for MemoryAccountSnapshots {
    fn belongs_to(&self, configuration: &StorageConfiguration) -> bool {
        self.backend.belongs_to(configuration)
    }
}

impl AccountSnapshots for MemoryAccountSnapshots {
    type Snapshot = MemoryAccountSnapshot;
    type Revision = String;

    async fn load(&self, id: UserId) -> Result<AccountSnapshot<Self>, IdentityError> {
        let Some(user) = self.backend.find_user_by_id(&id).await? else {
            return Ok(None);
        };
        let rev = user.concurrency_stamp().as_str().to_owned();
        Ok(Some(VersionedSnapshot {
            snapshot: MemoryAccountSnapshot(user),
            revision: rev,
        }))
    }

    async fn replace(
        &self,
        expected: String,
        snapshot: MemoryAccountSnapshot,
    ) -> Result<String, IdentityError> {
        let stamp = ConcurrencyStamp::parse(expected)
            .map_err(|_| IdentityError::Store(StoreError::CorruptStoredData))?;
        let update = UserUpdate::new(snapshot.0, stamp)
            .map_err(|_| IdentityError::Store(StoreError::CorruptStoredData))?;
        let updated = self.backend.update_user(update).await?;
        Ok(updated.concurrency_stamp().as_str().to_owned())
    }

    async fn delete(&self, id: UserId, expected: String) -> Result<(), IdentityError> {
        let Some(current) = self.backend.find_user_by_id(&id).await? else {
            return Err(IdentityError::Store(StoreError::NotFound));
        };
        if current.concurrency_stamp().as_str() != expected {
            return Err(IdentityError::Store(StoreError::TransactionConflict));
        }
        self.backend.delete_user(&id).await?;
        Ok(())
    }
}

/// Regional `DurableRequests` (Delivery / Notification / Job) retaining `BufferLease`s directly
/// inside `REGION_ID_RECORDS`.
pub struct MemoryRequestStore {
    configuration: StorageConfiguration,
    domain: RequestDomain,
    table: RegionalRecordTable,
}

impl MemoryRequestStore {
    #[must_use]
    pub const fn new(
        configuration: StorageConfiguration,
        domain: RequestDomain,
        table: RegionalRecordTable,
    ) -> Self {
        Self {
            configuration,
            domain,
            table,
        }
    }

    const fn domain_tag(&self) -> u8 {
        match self.domain {
            RequestDomain::Delivery => DOMAIN_DELIVERY,
            RequestDomain::Notification => DOMAIN_NOTIFICATION,
            RequestDomain::Job => DOMAIN_JOB,
        }
    }
}

impl StorageBound for MemoryRequestStore {
    fn belongs_to(&self, configuration: &StorageConfiguration) -> bool {
        self.configuration.same_configuration(configuration)
    }
}

impl DurableRequests for MemoryRequestStore {
    type Request = Vec<u8>;

    fn domain(&self) -> RequestDomain {
        self.domain
    }

    #[allow(clippy::unused_async_trait_impl)]
    async fn accept(
        &self,
        owner: UserId,
        id: Uuid,
        expires_at: Option<OffsetDateTime>,
        value: Vec<u8>,
    ) -> Result<AcceptedDocument<Vec<u8>>, IdentityError> {
        let rev =
            self.table
                .write_conditional(self.domain_tag(), owner, id, None, expires_at, &value)?;
        Ok(AcceptedDocument {
            id,
            revision: rev,
            value,
        })
    }

    #[allow(clippy::unused_async_trait_impl)]
    async fn find(
        &self,
        owner: UserId,
        id: Uuid,
        now: OffsetDateTime,
    ) -> Result<Option<VersionedDocument<Vec<u8>>>, IdentityError> {
        self.table
            .with_live_row(self.domain_tag(), owner, id, now, |rev, exp, bytes| {
                Ok(VersionedDocument {
                    id,
                    revision: rev,
                    expires_at: exp,
                    value: bytes.to_vec(),
                })
            })
    }

    #[allow(clippy::unused_async_trait_impl)]
    async fn update(
        &self,
        owner: UserId,
        id: Uuid,
        expected: Uuid,
        expires_at: Option<OffsetDateTime>,
        value: Vec<u8>,
    ) -> Result<Uuid, IdentityError> {
        self.table.write_conditional(
            self.domain_tag(),
            owner,
            id,
            Some(expected),
            expires_at,
            &value,
        )
    }
}

// ---------------------------------------------------------------------------
// SQLx-Turso Prepared Record Codec (`RawBytesCodec`)
// ---------------------------------------------------------------------------

#[cfg(feature = "sqlx-turso")]
pub struct RawBytesCodec;

#[cfg(feature = "sqlx-turso")]
impl effect_server_identity::store::records::RecordCodec<Vec<u8>> for RawBytesCodec {
    fn version(&self) -> NonZeroU16 {
        NonZeroU16::MIN
    }

    fn encode(
        &self,
        value: &Vec<u8>,
    ) -> Result<Vec<u8>, effect_server_identity::store::records::RecordError> {
        Ok(value.clone())
    }

    fn decode(
        &self,
        version: NonZeroU16,
        bytes: &[u8],
    ) -> Result<Vec<u8>, effect_server_identity::store::records::RecordError> {
        if version != NonZeroU16::MIN {
            return Err(effect_server_identity::store::records::RecordError::Corrupt);
        }
        Ok(bytes.to_vec())
    }
}

#[cfg(feature = "sqlx-turso")]
impl effect_server_identity::store::records::PreparedRecordCodec<Vec<u8>> for RawBytesCodec {
    fn encode_prepared(
        &self,
        value: &Vec<u8>,
        writer: &mut effect_server_identity::store::records::RecordWriter<'_>,
    ) -> Result<(), effect_server_identity::store::records::RecordError> {
        writer
            .extend_from_slice(value)
            .map_err(|_| effect_server_identity::store::records::RecordError::Bound)
    }

    fn decode_prepared(
        &self,
        version: NonZeroU16,
        bytes: &[u8],
    ) -> Result<Vec<u8>, effect_server_identity::store::records::RecordError> {
        if version != NonZeroU16::MIN {
            return Err(effect_server_identity::store::records::RecordError::Corrupt);
        }
        Ok(bytes.to_vec())
    }
}
