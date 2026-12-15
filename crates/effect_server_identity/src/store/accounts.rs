//! Atomic complete security-account snapshots beside native granular stores.
//!
//! Native managers may commit granular operations independently. Database triggers
//! maintain an aggregate revision for every related mutation so replacing a stale
//! whole snapshot cannot silently lose a claim/token/passkey/membership update.
//! Snapshot operations own their transaction and do not enroll ambient business SQL.

use super::schema::{collection_lookahead_sql, recovery_lookahead_sql};
use super::{
    SqlxIdentityStore,
    error::{command_error, provider_category},
    executor::{ProtectedUserName, StoreConnection, UuidText},
    native::{
        ensure_role_exists, ensure_rows_changed, insert_protected_indexes, read_claims,
        read_logins, read_protected_user_with_metadata, read_user_passkeys, row_integer_at,
        row_str_at, row_text_at, serialize_refreshed_user, validate_email_claim,
        validate_protected_claims,
    },
};
use effect_sql::{NativeOperation, SqlError, sql};
use identity_rs::identity::{
    StoreError,
    models::{
        AuthTokenName, AuthTokenValue, ConcurrencyStamp, IdentityClaim, IdentityUser,
        LoginProvider, NormalizedEmailAddress, RecoveryCodeHash, RoleId, UserId, UserLoginInfo,
        UserPasskeyInfo,
    },
};

/// Exact provider revision for whole-security-snapshot CAS. It is not an
/// authentication grant or the native manager's public concurrency stamp.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AccountRevision(#[doc = "Acknowledged provider aggregate revision sequence."] i64);
impl AccountRevision {
    /// Inspect the acknowledged nonnegative logical sequence for reconciliation.
    #[must_use]
    pub const fn value(self) -> i64 {
        self.0
    }
}
/// Secret native token entry in a private security snapshot; Debug is omitted.
pub struct AccountToken {
    /// Validated provider discriminator selected by native algorithms.
    pub provider: LoginProvider,
    /// Validated purpose/name key, independent of its secret value.
    pub name: AuthTokenName,
    /// Native validated secret token, never part of a public account view.
    pub value: AuthTokenValue,
}
/// Account persistence policy selected explicitly for one full security aggregate.
/// Ciphertext and keyed indexes stay separate from plaintext native snapshots.
pub enum AccountState {
    /// Owned native personal fields, boxed to keep the snapshot's state discriminator small.
    Plain(#[doc = "Owned validated plaintext native security account."] Box<IdentityUser>),
    /// Owned provider-protected fields and indexes, boxed without copying their payload.
    Protected(
        #[doc = "Owned protected personal fields with their native metadata and indexes."]
        Box<identity_rs::identity::protection::storage::ProtectedUserRecord>,
    ),
}
impl AccountState {
    /// Borrow validated security metadata; protected metadata contains no personal aliases.
    #[must_use]
    pub fn metadata(&self) -> &IdentityUser {
        match self {
            Self::Plain(user) => user,
            Self::Protected(record) => record.metadata(),
        }
    }
    /// Validate the exact selected native persistence policy before SQL mutation.
    fn validate(&self) -> Result<(), StoreError> {
        match self {
            Self::Plain(user) => user.validate().map_err(|_| StoreError::CorruptStoredData),
            Self::Protected(record) => record.validate(),
        }
    }
}
/// Full bounded native security snapshot, moved once into atomic persistence.
/// Application profile/personal-data inventories remain selected independent hooks.
pub struct AccountSnapshot {
    /// Native validated account metadata including lockout/password/security state.
    pub user: AccountState,
    /// Stable role IDs, preserving membership across native role rename.
    pub roles: Vec<RoleId>,
    /// Native validated claims, bounded at the pinned native capacity.
    pub claims: Vec<IdentityClaim>,
    /// Unique native external associations; these records do not establish provider proof.
    pub logins: Vec<UserLoginInfo>,
    /// Private native token records, including selected authenticator-key namespace.
    pub tokens: Vec<AccountToken>,
    /// Native one-use hashes only; plaintext recovery secrets are never accepted.
    pub recovery_hashes: Vec<RecoveryCodeHash>,
    /// Native validated passkeys, whose algorithm verification is selected separately.
    pub passkeys: Vec<UserPasskeyInfo>,
}
/// Acknowledged complete account state with its exact aggregate replacement revision.
pub struct VersionedAccount {
    /// Revision fencing every native granular security child mutation.
    pub revision: AccountRevision,
    /// Owned bounded security state, containing no borrowed SQL owner.
    pub snapshot: AccountSnapshot,
}
impl AccountSnapshot {
    /// Check native aggregate/collection bounds before starting SQL. Token count
    /// is explicitly bounded by the selected snapshot policy, not an invented default.
    fn validate(&self, token_capacity: usize) -> Result<(), StoreError> {
        self.user.validate()?;
        if self.roles.len() > super::schema::NATIVE_COLLECTION_LIMIT
            || self.claims.len() > super::schema::NATIVE_COLLECTION_LIMIT
            || self.logins.len() > super::schema::NATIVE_COLLECTION_LIMIT
            || self.passkeys.len() > super::schema::NATIVE_COLLECTION_LIMIT
            || self.recovery_hashes.len() > super::schema::NATIVE_RECOVERY_LIMIT
            || self.tokens.len() > token_capacity
        {
            return Err(StoreError::ConstraintViolation);
        }
        for passkey in &self.passkeys {
            passkey.validate()?;
        }
        Ok(())
    }
}
/// Selected atomic-snapshot capability with explicit token collection capacity.
#[derive(Clone)]
pub struct AtomicAccounts {
    /// Actual account backend, not a wrapper around memory/native-Turso storage.
    backend: SqlxIdentityStore,
    /// Maximum tokens allocated/persisted by this complete-snapshot API.
    token_capacity: std::num::NonZeroUsize,
}
impl AtomicAccounts {
    /// Select the same native backend and finite complete-snapshot token bound.
    #[must_use]
    pub const fn new(backend: SqlxIdentityStore, token_capacity: std::num::NonZeroUsize) -> Self {
        Self {
            backend,
            token_capacity,
        }
    }
    /// Check an optional/selected capability's definition ownership fence.
    #[must_use]
    pub fn belongs_to(&self, configuration: &crate::capabilities::StorageConfiguration) -> bool {
        std::sync::Arc::ptr_eq(&self.backend.identity, &configuration.identity)
    }
    /// Load one internally consistent complete security snapshot under native write
    /// authority, releasing the transaction before application/HTTP consumption.
    ///
    /// # Errors
    /// Returns a store error if security-lane admission, SQL execution, or decoding fails.
    pub async fn find(&self, id: &UserId) -> Result<Option<VersionedAccount>, StoreError> {
        /// Borrow the caller identity until one complete read settles.
        struct Read<'a> {
            /// Invocation security-record lane retained through aggregate account persistence.
            security: super::schema::SecurityScope,
            /// Exact native user identity.
            id: &'a UserId,
            /// Explicit token allocation bound for this snapshot interface.
            capacity: usize,
        }
        impl NativeOperation<Option<VersionedAccount>> for Read<'_> {
            /// Serialize aggregate reads under the same authoritative transaction as mutations.
            async fn run<'a>(
                self,
                c: &'a mut sqlx::TursoConnection,
            ) -> Result<Option<VersionedAccount>, SqlError>
            where
                Self: 'a,
            {
                let connection = StoreConnection::new(c, self.security);
                let result = load(&connection, self.id, self.capacity)
                    .await
                    .map_err(|error| connection.command_error(error));
                drop(connection);
                result
            }
        }
        sql! {
            transaction_operation; kernel: self.backend.kernel, operation: Read {
                security: self.backend.security_scope()?,
                id,
                capacity: self.token_capacity.get(),
            },
        }
        .await
        .map_err(|error| self.backend.narrow(error))
    }
    /// Create metadata/aliases/all bounded security children atomically and return
    /// the actual committed aggregate revision. Duplicate/uncertain outcomes propagate.
    ///
    /// # Errors
    /// Returns a store error if validation, uniqueness constraints, or SQL persistence fails.
    pub async fn create(
        &self,
        snapshot: AccountSnapshot,
        require_unique_email: bool,
    ) -> Result<AccountRevision, StoreError> {
        /// Move a complete aggregate into one native acknowledged create operation.
        struct Create {
            /// Invocation security-record lane retained through aggregate account persistence.
            security: super::schema::SecurityScope,
            /// Owned native state and security children, with no payload Clone bound.
            snapshot: AccountSnapshot,
            /// Native selected uniqueness policy, atomically persisted with aliases.
            unique: bool,
        }
        impl NativeOperation<AccountRevision> for Create {
            /// Insert the account and all relations under one shared kernel transaction.
            async fn run<'a>(
                self,
                c: &'a mut sqlx::TursoConnection,
            ) -> Result<AccountRevision, SqlError>
            where
                Self: 'a,
            {
                let connection = StoreConnection::new(c, self.security);
                let result = insert_account(&connection, &self.snapshot, self.unique)
                    .await
                    .map_err(|error| connection.command_error(error));
                drop(connection);
                result
            }
        }
        snapshot.validate(self.token_capacity.get())?;
        let outcome = sql! {
            transaction_operation; kernel: self.backend.kernel, operation: Create {
                security: self.backend.security_scope()?,
                snapshot,
                unique: require_unique_email,
            },
        }
        .await;
        self.backend.identity.bump_user_epoch();
        outcome.map_err(|error| self.backend.narrow(error))
    }
    /// Replace metadata/aliases/security children only at the exact full aggregate
    /// revision, then return its acknowledged new revision. No blind retry is performed.
    ///
    /// # Errors
    /// Returns a store error if validation, revision matching, constraints, or SQL persistence fails.
    pub async fn replace(
        &self,
        expected: AccountRevision,
        snapshot: AccountSnapshot,
    ) -> Result<AccountRevision, StoreError> {
        /// One moved replacement and its immutable expected aggregate fence.
        struct Replace {
            /// Invocation security-record lane retained through aggregate account persistence.
            security: super::schema::SecurityScope,
            /// Expected full aggregate revision, not merely metadata's native stamp.
            expected: AccountRevision,
            /// Complete owned snapshot whose relations replace the prior set.
            snapshot: AccountSnapshot,
        }
        impl NativeOperation<AccountRevision> for Replace {
            /// Locked revision check and every relation mutation share one durable boundary.
            async fn run<'a>(
                self,
                c: &'a mut sqlx::TursoConnection,
            ) -> Result<AccountRevision, SqlError>
            where
                Self: 'a,
            {
                let connection = StoreConnection::new(c, self.security);
                let result = replace_account(&connection, self.expected, &self.snapshot)
                    .await
                    .map_err(|error| connection.command_error(error));
                drop(connection);
                result
            }
        }
        snapshot.validate(self.token_capacity.get())?;
        let outcome = sql! { transaction_operation; kernel: self.backend.kernel, operation: Replace { security: self.backend.security_scope()?, expected, snapshot }, }
        .await;
        self.backend.identity.bump_user_epoch();
        outcome.map_err(|error| self.backend.narrow(error))
    }
    /// Delete only at the expected aggregate revision; foreign-key cascades remove
    /// related security state. Failed acknowledgment is not successful invalidation.
    ///
    /// # Errors
    /// Returns a store error if the expected revision mismatches or SQL deletion fails.
    pub async fn delete(&self, id: &UserId, expected: AccountRevision) -> Result<(), StoreError> {
        /// Borrow identity while conditionally deleting one full aggregate.
        struct Delete<'a> {
            /// Invocation security-record lane retained through aggregate account persistence.
            security: super::schema::SecurityScope,
            /// Exact native account identity.
            id: &'a UserId,
            /// Expected revision binding this destructive account command.
            expected: AccountRevision,
        }
        impl NativeOperation<()> for Delete<'_> {
            /// Compare/delete at the same SQL linearization point with real cascade ownership.
            async fn run<'a>(self, c: &'a mut sqlx::TursoConnection) -> Result<(), SqlError>
            where
                Self: 'a,
            {
                let connection = StoreConnection::new(c, self.security);
                let changed = connection
                    .execute(
                        "DELETE FROM effect_identity_users WHERE id=?1 AND aggregate_revision=?2",
                        (UuidText::from_uuid(self.id.as_uuid()), self.expected.0),
                    )
                    .await
                    .map_err(SqlError::from)?;
                drop(connection);
                ensure_rows_changed(changed, StoreError::TransactionConflict).map_err(command_error)
            }
        }
        let outcome = sql! { transaction_operation; kernel: self.backend.kernel, operation: Delete { security: self.backend.security_scope()?, id, expected }, }
        .await;
        self.backend.identity.bump_user_epoch();
        outcome.map_err(|error| self.backend.narrow(error))
    }
}
impl crate::services::AccountSnapshotMetadata for AccountSnapshot {
    /// Borrow only security metadata; encrypted fields retain their actual native representation.
    fn metadata(&self) -> &IdentityUser {
        self.user.metadata()
    }
}
impl crate::services::AccountSnapshots for AtomicAccounts {
    /// Complete native security aggregate returned by this atomic snapshot service.
    type Snapshot = AccountSnapshot;
    /// Provider-maintained aggregate revision used for conditional snapshot mutation.
    type Revision = AccountRevision;
    /// Scope the selected native snapshot interface so narrowed `StoreError` retains
    /// the original SQL failure/defect/interruption/cleanup at its Effect boundary.
    async fn load(
        &self,
        id: UserId,
    ) -> Result<
        Option<crate::services::VersionedSnapshot<AccountSnapshot, AccountRevision>>,
        crate::IdentityError,
    > {
        use crate::capabilities::NativeBackend;
        let backend = self.backend.scoped();
        let result = Self {
            backend: backend.clone(),
            token_capacity: self.token_capacity,
        }
        .find(&id)
        .await
        .map(|value| {
            value.map(|value| crate::services::VersionedSnapshot {
                snapshot: value.snapshot,
                revision: value.revision,
            })
        })
        .map_err(crate::IdentityError::Store);
        backend.capture_outcome(result)
    }
    /// Atomically acknowledge the expected aggregate revision and restore full scoped diagnostics.
    async fn replace(
        &self,
        expected: AccountRevision,
        snapshot: AccountSnapshot,
    ) -> Result<AccountRevision, crate::IdentityError> {
        use crate::capabilities::NativeBackend;
        let backend = self.backend.scoped();
        let result = Self::replace(
            &Self {
                backend: backend.clone(),
                token_capacity: self.token_capacity,
            },
            expected,
            snapshot,
        )
        .await
        .map_err(crate::IdentityError::Store);
        backend.capture_outcome(result)
    }
    /// Acknowledge deletion of the exact expected aggregate revision and restore scoped diagnostics.
    async fn delete(
        &self,
        id: UserId,
        expected: AccountRevision,
    ) -> Result<(), crate::IdentityError> {
        use crate::capabilities::NativeBackend;
        let backend = self.backend.scoped();
        let result = Self::delete(
            &Self {
                backend: backend.clone(),
                token_capacity: self.token_capacity,
            },
            &id,
            expected,
        )
        .await
        .map_err(crate::IdentityError::Store);
        backend.capture_outcome(result)
    }
}
/// Insert the account metadata, policy/protected tables, and bounded children inside one transaction.
async fn insert_account(
    connection: &StoreConnection<'_>,
    snapshot: &AccountSnapshot,
    unique: bool,
) -> Result<AccountRevision, StoreError> {
    let user = snapshot.user.metadata();
    let id = user.id();
    let id_text = UuidText::from_uuid(id.as_uuid());
    match &snapshot.user {
        AccountState::Plain(user) => {
            let name = user
                .normalized_user_name()
                .ok_or(StoreError::CorruptStoredData)?;
            let mut protected = connection
                .query("SELECT 1 FROM effect_identity_protected_users LIMIT 1", ())
                .await
                .map_err(provider_category)?;
            if protected.next().is_some() {
                return Err(StoreError::ConstraintViolation);
            }
            validate_email_claim(connection, user, unique).await?;
            connection
                .execute(
                    "INSERT INTO effect_identity_users(id,normalized_user_name,normalized_email,concurrency_stamp,payload) VALUES(?1,?2,?3,?4,?5)",
                    (
                        id_text,
                        name.as_str(),
                        user.normalized_email().map(NormalizedEmailAddress::as_str),
                        user.concurrency_stamp().as_str(),
                        connection.encode_security(user)?,
                    ),
                )
                .await
                .map_err(provider_category)?;
            connection
                .execute(
                    "INSERT INTO effect_identity_user_email_policy(user_id,require_unique) VALUES(?1,?2)",
                    (id_text, i64::from(unique)),
                )
                .await
                .map_err(provider_category)?;
        }
        AccountState::Protected(record) => {
            if record.require_unique_email() != unique {
                return Err(StoreError::ConstraintViolation);
            }
            let mut plain = connection
                .query(
                    "SELECT 1 FROM effect_identity_users u LEFT JOIN effect_identity_protected_users p ON p.user_id=u.id WHERE p.user_id IS NULL LIMIT 1",
                    (),
                )
                .await
                .map_err(provider_category)?;
            if plain.next().is_some() {
                return Err(StoreError::ConstraintViolation);
            }
            validate_protected_claims(connection, record).await?;
            connection
                .execute(
                    "INSERT INTO effect_identity_users(id,normalized_user_name,normalized_email,concurrency_stamp,payload) VALUES(?1,?2,NULL,?3,?4)",
                    (
                        id_text,
                        ProtectedUserName::from_uuid(id.as_uuid()),
                        user.concurrency_stamp().as_str(),
                        connection.encode_security(user)?,
                    ),
                )
                .await
                .map_err(provider_category)?;
            connection
                .execute(
                    "INSERT INTO effect_identity_protected_users(user_id,require_unique,payload) VALUES(?1,?2,?3)",
                    (
                        id_text,
                        i64::from(unique),
                        connection.encode_security(record)?,
                    ),
                )
                .await
                .map_err(provider_category)?;
            insert_protected_indexes(connection, record).await?;
        }
    }
    write_children(connection, snapshot).await?;
    revision(connection, &id).await
}

/// Conditionally replace account metadata and bounded children at the exact expected aggregate revision.
async fn replace_account(
    connection: &StoreConnection<'_>,
    expected: AccountRevision,
    snapshot: &AccountSnapshot,
) -> Result<AccountRevision, StoreError> {
    let id = snapshot.user.metadata().id();
    let id_text = UuidText::from_uuid(id.as_uuid());
    if revision(connection, &id).await? != expected {
        return Err(StoreError::TransactionConflict);
    }
    let stamp = ConcurrencyStamp::new();
    let user = snapshot.user.metadata();
    let mut rows = connection
        .query(
            "SELECT require_unique FROM effect_identity_protected_users WHERE user_id=?1",
            (id_text,),
        )
        .await
        .map_err(provider_category)?;
    let protected = rows.next();
    match &snapshot.user {
        AccountState::Plain(user) => {
            if protected.is_some() {
                return Err(StoreError::ConstraintViolation);
            }
            let name = user
                .normalized_user_name()
                .ok_or(StoreError::CorruptStoredData)?;
            validate_email_claim(connection, user, false).await?;
            let changed = connection
                .execute(
                    "UPDATE effect_identity_users SET normalized_user_name=?1,normalized_email=?2,concurrency_stamp=?3,payload=?4 WHERE id=?5 AND aggregate_revision=?6",
                    (
                        name.as_str(),
                        user.normalized_email().map(NormalizedEmailAddress::as_str),
                        stamp.as_str(),
                        serialize_refreshed_user(connection, user, &stamp)?,
                        id_text,
                        expected.0,
                    ),
                )
                .await
                .map_err(provider_category)?;
            ensure_rows_changed(changed, StoreError::TransactionConflict)?;
        }
        AccountState::Protected(record) => {
            let row = protected.ok_or(StoreError::ConstraintViolation)?;
            if row_integer_at(&row, 0)? != i64::from(record.require_unique_email()) {
                return Err(StoreError::ConstraintViolation);
            }
            validate_protected_claims(connection, record).await?;
            let changed = connection
                .execute(
                    "UPDATE effect_identity_users SET concurrency_stamp=?1,payload=?2 WHERE id=?3 AND aggregate_revision=?4",
                    (
                        stamp.as_str(),
                        serialize_refreshed_user(connection, user, &stamp)?,
                        id_text,
                        expected.0,
                    ),
                )
                .await
                .map_err(provider_category)?;
            ensure_rows_changed(changed, StoreError::TransactionConflict)?;
            connection
                .execute(
                    "UPDATE effect_identity_protected_users SET payload=?1 WHERE user_id=?2",
                    (connection.encode_security(record)?, id_text),
                )
                .await
                .map_err(provider_category)?;
            connection
                .execute(
                    "DELETE FROM effect_identity_protected_indexes WHERE user_id=?1",
                    (id_text,),
                )
                .await
                .map_err(provider_category)?;
            insert_protected_indexes(connection, record).await?;
        }
    }
    delete_children(connection, &id).await?;
    write_children(connection, snapshot).await?;
    revision(connection, &id).await
}

/// Read the nonnegative v1 aggregate sequence without interpreting absence as success.
async fn revision(
    connection: &StoreConnection<'_>,
    id: &UserId,
) -> Result<AccountRevision, StoreError> {
    let mut rows = connection
        .query(
            "SELECT aggregate_revision FROM effect_identity_users WHERE id=?1",
            (UuidText::from_uuid(id.as_uuid()),),
        )
        .await
        .map_err(provider_category)?;
    let row = rows.next().ok_or(StoreError::NotFound)?;
    let revision = row_integer_at(&row, 0)?;
    if revision < 0 {
        return Err(StoreError::CorruptStoredData);
    }
    Ok(AccountRevision(revision))
}
/// Read bounded roles, tokens, and recovery-code hashes for one account snapshot.
async fn load_account_collections(
    c: &StoreConnection<'_>,
    id_text: UuidText,
    token_capacity: usize,
) -> Result<(Vec<RoleId>, Vec<AccountToken>, Vec<RecoveryCodeHash>), StoreError> {
    let mut rows = c
        .query(
            collection_lookahead_sql!(
                "SELECT role_id FROM effect_identity_user_roles WHERE user_id=?1 ORDER BY role_id LIMIT ",
                ""
            ),
            (id_text,),
        )
        .await
        .map_err(provider_category)?;
    let mut roles = Vec::new();
    while let Some(row) = rows.next() {
        if roles.len() >= super::schema::NATIVE_COLLECTION_LIMIT {
            return Err(StoreError::CorruptStoredData);
        }
        roles.push(RoleId::parse(row_str_at(&row, 0)?).map_err(|_| StoreError::CorruptStoredData)?);
    }
    let mut rows = c
        .query(
            "SELECT login_provider,name,value FROM effect_identity_user_tokens WHERE user_id=?1 AND value IS NOT NULL ORDER BY login_provider,name LIMIT ?2",
            (
                id_text,
                i64::try_from(token_capacity)
                    .map_err(|_| StoreError::ConstraintViolation)?
                    .checked_add(1)
                    .ok_or(StoreError::ConstraintViolation)?,
            ),
        )
        .await
        .map_err(provider_category)?;
    let mut tokens = Vec::new();
    while let Some(row) = rows.next() {
        if tokens.len() >= token_capacity {
            return Err(StoreError::CorruptStoredData);
        }
        tokens.push(AccountToken {
            provider: LoginProvider::parse(row_text_at(&row, 0)?)
                .map_err(|_| StoreError::CorruptStoredData)?,
            name: AuthTokenName::parse(row_text_at(&row, 1)?)
                .map_err(|_| StoreError::CorruptStoredData)?,
            value: AuthTokenValue::parse(row_text_at(&row, 2)?)
                .map_err(|_| StoreError::CorruptStoredData)?,
        });
    }
    let mut rows = c
        .query(
            recovery_lookahead_sql!(
                "SELECT code_hash FROM effect_identity_user_recovery_code_hashes WHERE user_id=?1 ORDER BY id LIMIT ",
                ""
            ),
            (id_text,),
        )
        .await
        .map_err(provider_category)?;
    let mut recovery_hashes = Vec::new();
    while let Some(row) = rows.next() {
        if recovery_hashes.len() >= super::schema::NATIVE_RECOVERY_LIMIT {
            return Err(StoreError::CorruptStoredData);
        }
        recovery_hashes.push(rows.decode_security(&row, 0)?);
    }
    Ok((roles, tokens, recovery_hashes))
}
/// Read bounded native aggregate relations while the caller retains one writer snapshot.
async fn load(
    c: &StoreConnection<'_>,
    id: &UserId,
    token_capacity: usize,
) -> Result<Option<VersionedAccount>, StoreError> {
    let id_text = UuidText::from_uuid(id.as_uuid());
    let mut user_rows = c
        .query(
            "SELECT payload, aggregate_revision FROM effect_identity_users WHERE id=?1",
            (id_text,),
        )
        .await
        .map_err(provider_category)?;
    let Some(user_row) = user_rows.next() else {
        return Ok(None);
    };
    let user: IdentityUser = user_rows.decode_security(&user_row, 0)?;
    let revision_value = row_integer_at(&user_row, 1)?;
    if revision_value < 0 {
        return Err(StoreError::CorruptStoredData);
    }
    let revision = AccountRevision(revision_value);
    let user = if user.user_name().is_none() {
        AccountState::Protected(Box::new(
            read_protected_user_with_metadata(c, id, user).await?,
        ))
    } else {
        AccountState::Plain(Box::new(user))
    };
    let (roles, tokens, recovery_hashes) =
        load_account_collections(c, id_text, token_capacity).await?;
    let mut rows = c
        .query(
            collection_lookahead_sql!(
                "SELECT claim_type,claim_value FROM effect_identity_user_claims WHERE user_id=?1 ORDER BY id LIMIT ",
                ""
            ),
            (id_text,),
        )
        .await
        .map_err(provider_category)?;
    let claims = read_claims(&mut rows)?;
    let mut rows = c
        .query(
            collection_lookahead_sql!(
                "SELECT login_provider,provider_key,provider_display_name FROM effect_identity_user_logins WHERE user_id=?1 ORDER BY login_provider,provider_key LIMIT ",
                ""
            ),
            (id_text,),
        )
        .await
        .map_err(provider_category)?;
    let logins = read_logins(&mut rows)?;
    let mut rows = c
        .query(
            collection_lookahead_sql!(
                "SELECT payload FROM effect_identity_user_passkeys WHERE user_id=?1 ORDER BY credential_id LIMIT ",
                ""
            ),
            (id_text,),
        )
        .await
        .map_err(provider_category)?;
    let passkeys = read_user_passkeys(&mut rows, id)?;
    Ok(Some(VersionedAccount {
        revision,
        snapshot: AccountSnapshot {
            user,
            roles,
            claims,
            logins,
            tokens,
            recovery_hashes,
            passkeys,
        },
    }))
}
/// Remove only this owner's credential/authorization children before a checked replacement.
async fn delete_children(c: &StoreConnection<'_>, id: &UserId) -> Result<(), StoreError> {
    let id_text = UuidText::from_uuid(id.as_uuid());
    for text in [
        "DELETE FROM effect_identity_user_roles WHERE user_id=?1",
        "DELETE FROM effect_identity_user_claims WHERE user_id=?1",
        "DELETE FROM effect_identity_user_logins WHERE user_id=?1",
        "DELETE FROM effect_identity_user_tokens WHERE user_id=?1",
        "DELETE FROM effect_identity_user_recovery_code_hashes WHERE user_id=?1",
        "DELETE FROM effect_identity_user_passkeys WHERE user_id=?1",
    ] {
        c.execute(text, (id_text,))
            .await
            .map_err(provider_category)?;
    }
    Ok(())
}
/// Insert the validated bounded relation set inside the caller's existing transaction.
/// Database uniqueness/FKs protect aliases and stable membership identity across clients.
async fn write_children(
    c: &StoreConnection<'_>,
    snapshot: &AccountSnapshot,
) -> Result<(), StoreError> {
    let id = snapshot.user.metadata().id();
    let id_text = UuidText::from_uuid(id.as_uuid());
    for role in &snapshot.roles {
        ensure_role_exists(c, role).await?;
        c.execute(
            "INSERT INTO effect_identity_user_roles(user_id,role_id) VALUES(?1,?2)",
            (id_text, UuidText::from_uuid(role.as_uuid())),
        )
        .await
        .map_err(provider_category)?;
    }
    for claim in &snapshot.claims {
        c.execute(
            "INSERT INTO effect_identity_user_claims(user_id,claim_type,claim_value) VALUES(?1,?2,?3)",
            (
                id_text,
                claim.claim_type().as_str(),
                claim.claim_value().as_str(),
            ),
        )
        .await
        .map_err(provider_category)?;
    }
    for login in &snapshot.logins {
        c.execute(
            "INSERT INTO effect_identity_user_logins(user_id,login_provider,provider_key,provider_display_name) VALUES(?1,?2,?3,?4)",
            (
                id_text,
                login.login_provider().as_str(),
                login.provider_key().as_str(),
                login.provider_display_name(),
            ),
        )
        .await
        .map_err(provider_category)?;
    }
    for token in &snapshot.tokens {
        c.execute(
            "INSERT INTO effect_identity_user_tokens(user_id,login_provider,name,value) VALUES(?1,?2,?3,?4)",
            (
                id_text,
                token.provider.as_str(),
                token.name.as_str(),
                token.value.as_str(),
            ),
        )
        .await
        .map_err(provider_category)?;
    }
    for hash in &snapshot.recovery_hashes {
        c.execute(
            "INSERT INTO effect_identity_user_recovery_code_hashes(user_id,code_hash) VALUES(?1,?2)",
            (id_text, c.encode_security(hash)?),
        )
        .await
        .map_err(provider_category)?;
    }
    for passkey in &snapshot.passkeys {
        c.execute(
            "INSERT INTO effect_identity_user_passkeys(user_id,credential_id,payload) VALUES(?1,?2,?3)",
            (
                id_text,
                passkey.credential_id().as_bytes(),
                super::native::serialize_expected_passkey(c, id, passkey)?,
            ),
        )
        .await
        .map_err(provider_category)?;
    }
    Ok(())
}
