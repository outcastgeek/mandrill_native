//! Finite V04 grouped fixtures for native atomic contracts and selected capabilities.
//! These use real local `SQLx`/Turso transactions and native validators/providers;
//! no live provider, crypto certification, or alternative persistence is involved.
#![cfg(feature = "sqlx-turso")]

use effect::memory::{Bytes, FramePool, MemoryError, MemoryPlan, Partition, RegionId, RunFrames};
use effect::{Effect, EffectConstruction, Exit, PreparedAdmissionError, effect, effect_sync};
use effect_server::{reply, router};
use effect_server_identity::{
    IdentityError, IdentityStoragePolicy, SqlxIdentityStore,
    authority::{
        GrantPolicy, IdentityAuthority, IdentityClock, PermissionDecision, PermissionOperation,
        PermissionTarget, SelfGrant,
    },
    capabilities::StorageBound,
    store::{
        components::{KeyDocument, KeyRepository, KeyRingSnapshot},
        records::{RecordCategory, RecordCodec, RecordError, RecordPolicy, SqlRecordAdapter},
    },
};
use effect_server_identity::{identity, identity_endpoints, identity_store};
use identity_rs::identity::{
    StoreError,
    models::*,
    store::*,
    tokens::{UserTokenProvider, data_protection::DataProtectorTokenProvider},
};
use std::alloc::Layout;
use std::num::{NonZeroU16, NonZeroUsize};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};
use time::{Duration, OffsetDateTime};
use tokio::join;
use uuid::Uuid;

/// Map regional capacity refusal into `IdentityError` for test `EffectConstruction`s.
const fn identity_capacity_error(error: MemoryError) -> IdentityError {
    IdentityError::Admission(PreparedAdmissionError::Memory(error))
}

/// Map regional capacity refusal into `RecordError` for test record `EffectConstruction`s.
const fn record_capacity_error(error: MemoryError) -> RecordError {
    RecordError::Sql(effect_sql::SqlError::Memory(error))
}

/// Regional recipe and execution frame pools for contract tests.
struct TestRuntime {
    _memory: effect::memory::Memory<'static>,
    recipes: FramePool<'static>,
    run_frames: RunFrames,
}

impl TestRuntime {
    /// Prepare regional recipe, work, cleanup, and cancellation pools for one contract fixture.
    fn new(name: &'static str) -> Result<Self, Box<dyn std::error::Error>> {
        let region = RegionId::named(name);
        let total = Bytes::new(12 * 1024 * 1024);
        let memory = MemoryPlan::new(
            total,
            &[Partition {
                id: region,
                capacity: total,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let frame_layout = Layout::from_size_align(32 * 1024, 16)?;
        let recipes = memory.frames(region, 128, frame_layout)?;
        let work = memory.frames(region, 64, frame_layout)?;
        let cleanup = memory.frames(region, 64, frame_layout)?;
        let run_frames =
            RunFrames::new(work, cleanup)?.with_cancellation(&memory, region, 16, 0)?;
        Ok(Self {
            _memory: memory.seal(),
            recipes,
            run_frames,
        })
    }

    /// Derive a typed `EffectConstruction` mapping capacity refusals to `IdentityError`.
    fn construction<R: Send + Sync + 'static>(
        &self,
    ) -> Result<EffectConstruction<R, IdentityError>, Box<dyn std::error::Error>> {
        Ok(effect! { construction; pool: &self.recipes, on_capacity: identity_capacity_error, }?)
    }

    /// Derive a typed `EffectConstruction` mapping capacity refusals to `RecordError`.
    fn record_construction<R: Send + Sync + 'static>(
        &self,
    ) -> Result<EffectConstruction<R, RecordError>, Box<dyn std::error::Error>> {
        Ok(effect! { construction; pool: &self.recipes, on_capacity: record_capacity_error, }?)
    }

    /// Retain a handle to the prepared execution frames for `effect! { run_with_frames; ... }`.
    fn frames(&self) -> Result<RunFrames, Box<dyn std::error::Error>> {
        Ok(self.run_frames.try_clone()?)
    }
}

/// One isolated local database, with actual schema and independent pool leases.
async fn backend() -> Result<SqlxIdentityStore, Box<dyn std::error::Error>> {
    let path = std::env::temp_dir().join(format!("effect-identity-v04-{}.sqlite", Uuid::new_v4()));
    let options = sqlx::TursoConnectOptions::new()
        .filename(path)
        .create_if_missing(true)
        .pragma("foreign_keys", Some("ON".into()));
    let pool = sqlx::TursoPoolOptions::new()
        .max_connections(4)
        .connect_with(options)
        .await?;
    let store = identity_store! {
        sqlx;
        pool: pool,
        policy: IdentityStoragePolicy {
            challenge_capacity: NonZeroUsize::MIN,
            utc_now: OffsetDateTime::now_utc,
        },
    }?;
    identity_store! { initialize; backend: store, }.await?;
    Ok(store)
}
/// Prepare only validated creation fields; persistence supplies actual atomic state.
async fn account(
    store: &SqlxIdentityStore,
    name: &str,
) -> Result<IdentityUser, Box<dyn std::error::Error>> {
    let user = IdentityUser::with_user_name(UserName::parse(name)?)
        .with_normalized_user_name(Some(NormalizedUserName::parse(name.to_ascii_uppercase())?))?;
    Ok(store
        .create_user(NewUser::from_aggregate(user, false)?)
        .await?)
}
/// Exercise normalized uniqueness, expected revisions and serialized counters.
#[tokio::test]
async fn aggregate_uniqueness_revision_and_counter() -> Result<(), Box<dyn std::error::Error>> {
    let store = backend().await?;
    let user = account(&store, "Maya").await?;
    let id = user.id();
    assert!(account(&store, "Maya").await.is_err());
    let previous = user.concurrency_stamp().clone();
    let current = store
        .update_user(UserUpdate::new(user, previous.clone())?)
        .await?;
    assert_ne!(current.concurrency_stamp(), &previous);
    assert!(matches!(
        store.update_user(UserUpdate::new(current, previous)?).await,
        Err(StoreError::TransactionConflict)
    ));
    let (a, b) = join!(
        store.increment_access_failed_count(&id),
        store.increment_access_failed_count(&id)
    );
    let mut counts = [a?, b?];
    counts.sort_unstable();
    assert_eq!(counts, [1, 2]);
    account(&store, "SecondCustomer").await?;
    let page = store.list_users_page(None, NonZeroU16::MIN).await?;
    assert_eq!(page.users().len(), 1);
    let cursor = page.next().ok_or("missing bounded continuation")?;
    let next = store.list_users_page(Some(cursor), NonZeroU16::MIN).await?;
    drop(store);
    assert_eq!(next.users().len(), 1);
    assert!(next.next().is_none());
    Ok(())
}
/// Exercise exact token replacement, recovery consumption and native passkey CAS.
#[tokio::test]
async fn exact_tokens_recovery_and_passkey_revision() -> Result<(), Box<dyn std::error::Error>> {
    let store = backend().await?;
    let id = account(&store, "ReceiptCustomer").await?.id();
    let provider = LoginProvider::parse("Cafe")?;
    let name = AuthTokenName::parse("refresh")?;
    store
        .set_authentication_token(
            &id,
            LoginProvider::parse("Cafe")?,
            AuthTokenName::parse("refresh")?,
            Some(AuthTokenValue::parse("old")?),
        )
        .await?;
    assert!(
        store
            .replace_authentication_token_if_matches(
                &id,
                &provider,
                &name,
                &AuthTokenValue::parse("old")?,
                AuthTokenValue::parse("new")?
            )
            .await?
    );
    assert!(
        !store
            .replace_authentication_token_if_matches(
                &id,
                &provider,
                &name,
                &AuthTokenValue::parse("old")?,
                AuthTokenValue::parse("replay")?
            )
            .await?
    );
    store
        .set_authentication_token(&id, provider, name, None)
        .await?;
    let code = RecoveryCode::parse("CAFE-RECOVERY-ONE")?;
    store
        .replace_recovery_codes(&id, vec![RecoveryCodeHash::hash(&code)])
        .await?;
    assert!(store.redeem_recovery_code(&id, &code).await?);
    assert!(!store.redeem_recovery_code(&id, &code).await?);
    let credential = PasskeyCredentialId::parse(vec![1, 2, 3])?;
    let material = PasskeyCredentialMaterial::new(
        PasskeyPublicKey::parse(vec![1])?,
        PasskeyAttestationObject::parse(vec![2])?,
        PasskeyClientDataJson::parse(vec![3])?,
    );
    let passkey = UserPasskeyInfo::new(
        credential,
        material,
        OffsetDateTime::now_utc(),
        0,
        None,
        PasskeyFlags::new(true, false, false)?,
    )?;
    store.add_or_update_passkey(&id, passkey).await?;
    let credential = PasskeyCredentialId::parse(vec![1, 2, 3])?;
    let expected = store
        .get_passkey(&id, &credential)
        .await?
        .ok_or("missing passkey")?;
    let update = store
        .get_passkey(&id, &credential)
        .await?
        .ok_or("missing passkey")?
        .with_name(Some(PasskeyName::parse("Maya's phone")?));
    assert!(
        store
            .update_passkey_if_matches(&id, &expected, update)
            .await?
    );
    let stale = store
        .get_passkey(&id, &credential)
        .await?
        .ok_or("missing passkey")?;
    let stale_updated = store
        .update_passkey_if_matches(&id, &expected, stale)
        .await?;
    drop(store);
    assert!(!stale_updated);
    Ok(())
}
/// Exercise one-use ceremony and browser pending consumption at actual CAS boundaries.
#[tokio::test]
async fn challenges_and_browser_pending_are_consumed_once() -> Result<(), Box<dyn std::error::Error>>
{
    let store = backend().await?;
    let id = account(&store, "BrowserCustomer").await?.id();
    let now = OffsetDateTime::now_utc();
    let challenge = PasskeyChallenge::parse(vec![9; 32])?;
    store
        .store_passkey_challenge(PasskeyChallengeState::new(
            challenge,
            PasskeyChallengePurpose::Registration,
            Some(id),
            "https://cafe.example",
            "cafe.example",
            true,
            now + Duration::minutes(5),
        )?)
        .await?;
    let challenge = PasskeyChallenge::parse(vec![9; 32])?;
    assert!(
        store
            .take_passkey_challenge(&challenge, PasskeyChallengePurpose::Registration, now)
            .await?
            .is_some()
    );
    assert!(
        store
            .take_passkey_challenge(&challenge, PasskeyChallengePurpose::Registration, now)
            .await?
            .is_none()
    );
    let context_id = Uuid::new_v4();
    let token = AuthTokenValue::parse("ab".repeat(32))?;
    store
        .create_browser_context(
            BrowserContext::new(
                context_id,
                AuthTokenValue::parse("ab".repeat(32))?,
                [7; 32],
                now + Duration::minutes(5),
            )?,
            now,
            2,
        )
        .await?;
    let pending = AuthTokenValue::parse("native-purpose-protected-proof")?;
    assert!(
        store
            .replace_browser_pending_authentication(
                context_id,
                &token,
                None,
                Some(AuthTokenValue::parse("native-purpose-protected-proof")?),
                now
            )
            .await?
    );
    assert!(
        store
            .replace_browser_pending_authentication(context_id, &token, Some(&pending), None, now)
            .await?
    );
    let replayed = store
        .replace_browser_pending_authentication(context_id, &token, Some(&pending), None, now)
        .await?;
    drop(store);
    assert!(!replayed);
    Ok(())
}
/// Owned non-Clone auxiliary value proves the codec/adapter imposes no payload Clone.
struct Receipt(#[doc = "Owned fixture state moved through the selected record codec."] bool);
/// Explicit fixture codec/version; malformed values fail distinctly from absence.
struct ReceiptCodec;
impl RecordCodec<Receipt> for ReceiptCodec {
    /// One private selected document format.
    fn version(&self) -> NonZeroU16 {
        NonZeroU16::MIN
    }
    /// Encode by borrow, preserving original callback ownership.
    fn encode(&self, value: &Receipt) -> Result<Vec<u8>, RecordError> {
        Ok(vec![u8::from(value.0)])
    }
    /// Reject unknown versions and malformed receipt data.
    fn decode(&self, version: NonZeroU16, bytes: &[u8]) -> Result<Receipt, RecordError> {
        match (version, bytes) {
            (NonZeroU16::MIN, [0]) => Ok(Receipt(false)),
            (NonZeroU16::MIN, [1]) => Ok(Receipt(true)),
            _ => Err(RecordError::Corrupt),
        }
    }
}
/// Verify foreign authorities and mismatched storage owners are rejected.
async fn verify_foreign_ownership_fence(
    store: &SqlxIdentityStore,
    other: SqlxIdentityStore,
    policy_grants: GrantPolicy,
    policy: RecordPolicy,
    grant: &SelfGrant,
) -> Result<(), Box<dyn std::error::Error>> {
    let foreign = IdentityAuthority::new(
        other.clone(),
        IdentityClock::new(OffsetDateTime::now_utc),
        policy_grants,
    )?;
    let revalidated = foreign.revalidate(grant).await;
    drop(foreign);
    assert!(matches!(
        revalidated,
        Err(IdentityError::WrongConfiguration)
    ));
    let receipts = identity_store! {
        record_adapter;
        backend: store.clone(), category: RecordCategory::Consent, policy: policy, codec: ReceiptCodec,
    };
    assert!(!StorageBound::belongs_to(&receipts, &other.configuration()));
    assert!(
        identity_store! {
            backend: other,
            consent: receipts,
        }
        .is_err()
    );
    Ok(())
}

/// Verify permission revalidation rejects action, target, and operation drift.
async fn verify_permission_revalidation(
    authority: &IdentityAuthority<SqlxIdentityStore>,
    grant: &SelfGrant,
    target: UserId,
) -> Result<(), Box<dyn std::error::Error>> {
    let permission_revision = Uuid::new_v4();
    let expires_at = OffsetDateTime::now_utc() + Duration::minutes(1);
    let permission = authority
        .permission(
            grant,
            std::sync::Arc::from("cafe.receipts.edit"),
            std::sync::Arc::from("Maya.receipts"),
            move |_, _, _| async move {
                Ok(PermissionDecision {
                    allowed: true,
                    revision: permission_revision,
                    expires_at,
                    target: PermissionTarget::Account(target),
                    operation: PermissionOperation::AccountMutation,
                })
            },
        )
        .await?;
    assert!(matches!(
        authority
            .revalidate_permission(
                &permission,
                "cafe.receipts.read",
                "Maya.receipts",
                move |_, _, _| async move {
                    Ok(PermissionDecision {
                        allowed: true,
                        revision: permission_revision,
                        expires_at,
                        target: PermissionTarget::Account(target),
                        operation: PermissionOperation::AccountMutation,
                    })
                }
            )
            .await,
        Err(IdentityError::StaleGrant)
    ));
    assert!(matches!(
        authority
            .revalidate_permission(
                &permission,
                "cafe.receipts.edit",
                "Maya.receipts",
                move |_, _, _| async move {
                    Ok(PermissionDecision {
                        allowed: true,
                        revision: permission_revision,
                        expires_at,
                        target: PermissionTarget::Accounts,
                        operation: PermissionOperation::AccountsRead,
                    })
                }
            )
            .await,
        Err(IdentityError::StaleGrant)
    ));
    Ok(())
}

/// Verify callback DSL delivery and notification workflows persist before callback dispatch.
async fn verify_delivery_and_notification_callbacks(
    store: &SqlxIdentityStore,
    policy: RecordPolicy,
    policy_grants: GrantPolicy,
    provider: &DataProtectorTokenProvider<KeyRingSnapshot>,
    token: &str,
) -> Result<(), Box<dyn std::error::Error>> {
    use effect_server_identity::{
        services::{DeliverySelection, NotificationSelection},
        store::auxiliary::{RequestKind, RequestRepository},
    };
    let requests = identity! {
        storage: identity_store! {
            backend: store.clone(),
            delivery: RequestRepository::new(store.clone(), RequestKind::Delivery, policy, ReceiptCodec),
            notifications: RequestRepository::new(store.clone(), RequestKind::Notification, policy, ReceiptCodec),
        }?,
        native_factory |backend, _clock, _policies| { Ok(backend) },
        errors |error| { error }, clock: IdentityClock::new(OffsetDateTime::now_utc),
        grant_policy: policy_grants, admission: NonZeroUsize::MIN,
    }?;
    let runtime = TestRuntime::new("keys-grants")?;
    let storage = runtime.construction::<()>()?;
    let actor = requests
        .authority()
        .bearer(provider, token)
        .await?
        .ok_or("callback actor proof")?;
    let delivery_id = Uuid::new_v4();
    let delivery: Effect<Uuid, IdentityError> = identity! {
        identity: requests.clone(), storage: &storage, deliver(actor.clone(), delivery_id, None, Receipt(true)),
        transport |accepted| { assert!(accepted.value.0); Ok(accepted.id) },
    };
    assert!(
        requests
            .storage()
            .delivery_store()?
            .find(
                &actor.user_id().to_string(),
                delivery_id,
                OffsetDateTime::now_utc()
            )
            .await?
            .is_none()
    );
    assert!(matches!(
        effect! { run_with_frames; program: &delivery, environment: Arc::new(()), frames: runtime.frames()?, }.await,
        Exit::Success(id) if id == delivery_id
    ));
    assert!(
        requests
            .storage()
            .delivery_store()?
            .find(
                &actor.user_id().to_string(),
                delivery_id,
                OffsetDateTime::now_utc()
            )
            .await?
            .is_some()
    );
    let notification_id = Uuid::new_v4();
    let notification: Effect<(), IdentityError> = identity! {
        identity: requests.clone(), storage: &storage, notify(actor.clone(), notification_id, None, Receipt(false)),
        dispatch |accepted| {
            assert!(!accepted.value.0);
            Err(IdentityError::Configuration("fixture dispatch rejected"))
        },
    };
    assert!(matches!(
        effect! { run_with_frames; program: &notification, environment: Arc::new(()), frames: runtime.frames()?, }.await,
        Exit::Fail(IdentityError::Configuration("fixture dispatch rejected"))
    ));
    let notification_found = requests
        .storage()
        .notification_store()?
        .find(
            &actor.user_id().to_string(),
            notification_id,
            OffsetDateTime::now_utc(),
        )
        .await?
        .is_some();
    drop(requests);
    assert!(notification_found);
    Ok(())
}

/// Verify refreshing the account security stamp invalidates prior grants.
async fn verify_stamp_invalidation(
    store: &SqlxIdentityStore,
    user_id: UserId,
    authority: &IdentityAuthority<SqlxIdentityStore>,
    grant: &SelfGrant,
) -> Result<(), Box<dyn std::error::Error>> {
    let current = store
        .find_user_by_id(&user_id)
        .await?
        .ok_or("missing current user")?;
    let revision = current.concurrency_stamp().clone();
    store
        .update_user(UserUpdate::new(
            current.with_refreshed_security_stamp(),
            revision,
        )?)
        .await?;
    assert!(matches!(
        authority.revalidate(grant).await,
        Err(IdentityError::StaleGrant)
    ));
    Ok(())
}

/// Verify conditional replace conflict and removal on the selected receipt adapter.
async fn verify_receipt_crud(
    store: SqlxIdentityStore,
    policy: RecordPolicy,
) -> Result<(), Box<dyn std::error::Error>> {
    let receipts = identity_store! {
        record_adapter;
        backend: store, category: RecordCategory::Consent, policy: policy, codec: ReceiptCodec,
    };
    let key = Uuid::new_v4();
    let revision = receipts.create("Maya", key, None, Receipt(true)).await?;
    assert!(
        receipts
            .replace("Maya", key, Uuid::new_v4(), None, Receipt(false))
            .await
            .is_err()
    );
    let removed = receipts.remove("Maya", key, revision).await?;
    drop(receipts);
    assert!(removed);
    Ok(())
}

/// Exercise key acknowledgment/reload, real native verification and ownership fences.
#[tokio::test]
async fn keys_grants_and_selected_auxiliary_ownership() -> Result<(), Box<dyn std::error::Error>> {
    let store = backend().await?;
    let user = account(&store, "KeyCustomer").await?;
    let policy = RecordPolicy {
        max_bytes: NonZeroUsize::new(8192).ok_or("byte bound")?,
        page_limit: NonZeroU16::MIN,
    };
    let id = Uuid::new_v4();
    let keys = KeyRepository::new(store.clone(), "cafe-keys".into(), id, policy);
    let xml = format!(
        r#"<key id="{}" version="1"><creationDate>2020-01-01T00:00:00Z</creationDate><activationDate>2020-01-01T00:00:00Z</activationDate><expirationDate>2030-01-01T00:00:00Z</expirationDate><descriptor deserializerType="AuthenticatedEncryptorDescriptorDeserializer"><descriptor><encryption algorithm="AES_256_CBC"/><validation algorithm="HMACSHA256"/><masterKey><value>{}==</value></masterKey></descriptor></descriptor></key>"#,
        Uuid::new_v4(),
        "A".repeat(86)
    );
    let published = keys.persist(None, KeyDocument::parse(xml)?).await?;
    let reloaded_revision = keys.reload(OffsetDateTime::now_utc()).await?.revision();
    drop(keys);
    assert_eq!(reloaded_revision, published.revision());
    let provider = DataProtectorTokenProvider::new(published);
    let token = provider
        .generate(identity_rs::identity::tokens::ACCESS_TOKEN_PURPOSE, &user)
        .await?;
    let token = format!("v1.{}.{}", user.id(), token);
    let policy_grants = GrantPolicy {
        self_lifetime: Duration::minutes(10),
        recent_lifetime: Duration::minutes(2),
    };
    let authority = IdentityAuthority::new(
        store.clone(),
        IdentityClock::new(OffsetDateTime::now_utc),
        policy_grants,
    )?;
    let grant = authority
        .bearer(&provider, &token)
        .await?
        .ok_or("native proof rejected")?;
    verify_foreign_ownership_fence(&store, backend().await?, policy_grants, policy, &grant).await?;
    verify_permission_revalidation(&authority, &grant, user.id()).await?;
    verify_delivery_and_notification_callbacks(&store, policy, policy_grants, &provider, &token)
        .await?;
    verify_stamp_invalidation(&store, user.id(), &authority, &grant).await?;
    drop(authority);
    verify_receipt_crud(store, policy).await
}

/// Owned non-Clone workflow input retained until its single execution.
struct OwnedReceipt(
    #[doc = "Owned non-Clone workflow input retained until its single execution."] String,
);

/// Drop-counted callback capture proving one-shot workflow ownership retirement.
struct OperationCapture(
    #[doc = "Shared drop counter proving callback capture retirement."]
    std::sync::Arc<std::sync::atomic::AtomicUsize>,
);

impl Drop for OperationCapture {
    /// Record callback capture retirement without cloning its owned input.
    fn drop(&mut self) {
        self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    }
}

/// Extracted factory expressions retain field order; native work and owned inputs stay lazy.
#[tokio::test]
async fn dsl_factory_order_and_once_ownership() -> Result<(), Box<dyn std::error::Error>> {
    use effect_server_identity::policies::IdentityPolicies;
    use std::sync::Mutex;
    let store = backend().await?;
    let events = Arc::new(Mutex::new(Vec::new()));
    let observed = events.clone();
    let calls = Arc::new(AtomicUsize::new(0));
    let factory_calls = calls.clone();
    let selected = identity! {
        storage: { events.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push(0); identity_store! { backend: store }? },
        native_factory: {
            events.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push(1);
            move |backend: SqlxIdentityStore, _clock: IdentityClock, _policies: Arc<IdentityPolicies>| {
                factory_calls.fetch_add(1, Ordering::SeqCst); Ok(backend)
            }
        },
        errors: { events.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push(2); std::convert::identity::<IdentityError> },
        clock: IdentityClock::new(OffsetDateTime::now_utc),
        grant_policy: GrantPolicy { self_lifetime: Duration::minutes(5), recent_lifetime: Duration::minutes(1) },
        admission: NonZeroUsize::MIN,
    }?;
    assert_eq!(
        *observed.lock().map_err(|_| "field order mutex")?,
        vec![0, 1, 2]
    );
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    let runtime = TestRuntime::new("dsl-factory")?;
    let endpoint_storage = runtime.construction::<effect_server::RequestEnv<()>>()?;
    let request_storage_1 = endpoint_storage.try_clone()?;
    let request_storage_2 = endpoint_storage.try_clone()?;
    let action_storage = runtime.construction::<()>()?;
    let route_events = observed.clone();
    #[expect(
        clippy::significant_drop_tightening,
        reason = "identity_endpoints! shadows its internal builder binding across route operations"
    )]
    let _routes: effect_server::Router<IdentityError, effect_server::RequestEnv<()>> = identity_endpoints! {
        identity: selected.clone(), storage: endpoint_storage, prefix: "/",
        route {
            method: { route_events.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push(3); http::Method::GET },
            path: "/first",
            input: { route_events.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push(4); make_identity_request(request_storage_1) },
            workflow |_identity, request| { request },
            render |_request| { reply! { native(http::Response::new(axum::body::Body::empty())) } },
        },
        include: { route_events.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push(5); router! {}? },
        route {
            method: { route_events.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push(6); http::Method::POST },
            path: "/second", input: make_identity_request(request_storage_2),
            workflow |_identity, request| { request },
            render |_request| { reply! { native(http::Response::new(axum::body::Body::empty())) } },
        },
    }?;
    assert_eq!(
        *observed.lock().map_err(|_| "field order mutex")?,
        vec![0, 1, 2, 3, 4, 5, 6]
    );
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    let retired = Arc::new(AtomicUsize::new(0));
    let capture = OperationCapture(retired.clone());
    let read: Effect<String, IdentityError> = identity! {
        identity: selected.clone(), storage: &action_storage, invoke_once(OwnedReceipt("one receipt".into())),
        native: move |_backend, receipt: OwnedReceipt, _authority, _policies| {
            let _capture = &capture;
            async move { Ok(receipt.0) }
        },
    };
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    assert_eq!(retired.load(Ordering::SeqCst), 0);
    assert!(matches!(
        effect! { run_with_frames; program: &read, environment: Arc::new(()), frames: runtime.frames()?, }.await,
        Exit::Success(value) if value == "one receipt"
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert_eq!(retired.load(Ordering::SeqCst), 1);
    assert!(matches!(
        effect! { run_with_frames; program: &read, environment: Arc::new(()), frames: runtime.frames()?, }.await,
        Exit::Die(_)
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    let rejected: Effect<(), IdentityError> = identity! {
        identity: selected, storage: &action_storage, authorize_once(()),
        authorize |_input, _authority, _policies| { Err(IdentityError::Unauthorized) },
    };
    drop(selected);
    assert!(matches!(
        effect! { run_with_frames; program: &rejected, environment: Arc::new(()), frames: runtime.frames()?, }.await,
        Exit::Fail(IdentityError::Unauthorized)
    ));
    Ok(())
}

/// Extracted typed request recipe; its payload transfers only when the route runs.
fn make_identity_request(
    storage: EffectConstruction<effect_server::RequestEnv<()>, IdentityError>,
) -> impl Fn(
    effect_server::Request,
) -> effect::Effect<effect_server::Request, IdentityError, effect_server::RequestEnv<()>>
+ Send
+ Sync
+ 'static {
    move |request| effect_sync! { once; storage: &storage, body { request }, }
}

/// Persisted role, claim, key provider, and bearer token fixture for policy contract tests.
struct PolicyAccountFixture {
    user_id: UserId,
    role: NormalizedUserName,
    read_claim: IdentityClaim,
    provider: DataProtectorTokenProvider<KeyRingSnapshot>,
    token: String,
}

/// Concrete native user manager assembled for the policy authorization contract test.
type PolicyUserManager = identity_rs::identity::manager::UserManager<
    SqlxIdentityStore,
    effect_server_identity::components::Retained<
        identity_rs::identity::validation::DefaultUserValidator,
    >,
    effect_server_identity::components::Retained<
        identity_rs::identity::password::DefaultPasswordHasher<
            identity_rs::identity::password::OsRandomBytes,
        >,
    >,
    effect_server_identity::components::Retained<
        identity_rs::identity::password::DefaultPasswordValidator,
    >,
    effect_server_identity::components::Retained<
        identity_rs::identity::normalization::UpperInvariantLookupNormalizer,
    >,
    identity_rs::identity::error::DefaultIdentityErrorDescriber,
>;

/// Retained native components used by `native_authorization_roles_permissions_and_guard_order`.
struct PolicyComponents {
    validator: effect_server_identity::components::Retained<
        identity_rs::identity::validation::DefaultUserValidator,
    >,
    hasher: effect_server_identity::components::Retained<
        identity_rs::identity::password::DefaultPasswordHasher<
            identity_rs::identity::password::OsRandomBytes,
        >,
    >,
    passwords: effect_server_identity::components::Retained<
        identity_rs::identity::password::DefaultPasswordValidator,
    >,
    normalizer: effect_server_identity::components::Retained<
        identity_rs::identity::normalization::UpperInvariantLookupNormalizer,
    >,
}

impl PolicyComponents {
    /// Construct retained native components for policy authorization checks.
    fn new() -> Result<Self, Box<dyn std::error::Error>> {
        use effect_server_identity::components::Retained;
        use identity_rs::identity::{
            normalization::UpperInvariantLookupNormalizer,
            password::{
                DefaultPasswordHasher, DefaultPasswordValidator, OsRandomBytes,
                PasswordHasherOptions,
            },
            validation::DefaultUserValidator,
        };
        Ok(Self {
            validator: Retained::new(DefaultUserValidator::new()),
            hasher: Retained::new(DefaultPasswordHasher::with_options_and_random(
                PasswordHasherOptions::new(100_000)?,
                OsRandomBytes,
            )),
            passwords: Retained::new(DefaultPasswordValidator::new()),
            normalizer: Retained::new(UpperInvariantLookupNormalizer::new()),
        })
    }

    /// Build one invocation-scoped `UserManager` over `backend` and `clock`.
    fn build_user_manager(
        &self,
        backend: SqlxIdentityStore,
        clock: IdentityClock,
    ) -> Result<PolicyUserManager, IdentityError> {
        use identity_rs::identity::{error::DefaultIdentityErrorDescriber, manager::UserManager};
        UserManager::with_components_and_error_describer(
            backend,
            self.validator
                .try_clone()
                .map_err(identity_capacity_error)?,
            self.hasher.try_clone().map_err(identity_capacity_error)?,
            self.passwords
                .try_clone()
                .map_err(identity_capacity_error)?,
            self.normalizer
                .try_clone()
                .map_err(identity_capacity_error)?,
            DefaultIdentityErrorDescriber,
        )
        .with_utc_now(clock.callable())
        .with_password_work_limit(NonZeroUsize::MIN)
        .map_err(IdentityError::Native)
    }
}

/// Persist an account with role, permission claim, protection keys, and a signed bearer token.
async fn setup_policy_account(
    store: &SqlxIdentityStore,
) -> Result<PolicyAccountFixture, Box<dyn std::error::Error>> {
    let user = account(store, "PolicyCustomer").await?;
    store
        .create_role(NewRole::new(UserName::parse("Customer")?)?)
        .await?;
    let role = NormalizedUserName::parse("CUSTOMER")?;
    store.add_user_to_role(&user.id(), role.clone()).await?;
    let read_claim = IdentityClaim::new(
        ClaimType::parse("permission")?,
        ClaimValue::parse("pickup.read")?,
    );
    store
        .add_user_claims(&user.id(), vec![read_claim.clone()])
        .await?;
    let keys = KeyRepository::new(
        store.clone(),
        "policy-keys".into(),
        Uuid::new_v4(),
        RecordPolicy {
            max_bytes: NonZeroUsize::new(8192).ok_or("key bytes")?,
            page_limit: NonZeroU16::MIN,
        },
    );
    let xml = format!(
        r#"<key id="{}" version="1"><creationDate>2020-01-01T00:00:00Z</creationDate><activationDate>2020-01-01T00:00:00Z</activationDate><expirationDate>2030-01-01T00:00:00Z</expirationDate><descriptor deserializerType="AuthenticatedEncryptorDescriptorDeserializer"><descriptor><encryption algorithm="AES_256_CBC"/><validation algorithm="HMACSHA256"/><masterKey><value>{}==</value></masterKey></descriptor></descriptor></key>"#,
        Uuid::new_v4(),
        "A".repeat(86)
    );
    let provider =
        DataProtectorTokenProvider::new(keys.persist(None, KeyDocument::parse(xml)?).await?);
    drop(keys);
    let user = store
        .find_user_by_id(&user.id())
        .await?
        .ok_or("policy account")?;
    let token = provider
        .generate(identity_rs::identity::tokens::ACCESS_TOKEN_PURPOSE, &user)
        .await?;
    let token = format!("v1.{}.{}", user.id(), token);
    Ok(PolicyAccountFixture {
        user_id: user.id(),
        role,
        read_claim,
        provider,
        token,
    })
}

/// Build a `/pickup` request carrying a forged public native ticket extension.
fn build_policy_request() -> Result<effect_server::Request, Box<dyn std::error::Error>> {
    use effect::Cancellation;
    use effect_server::Request;
    use identity_rs::identity::{
        axum::AuthenticatedIdentity,
        principal::{ClaimsIdentity, ClaimsPrincipal},
        ticket::AuthenticationTicket,
    };
    let request = Request::from_native(
        http::Request::builder()
            .uri("/pickup")
            .body(axum::body::Body::empty())?,
        Cancellation::try_new()?,
    )?;
    // A public native ticket extension cannot supply this definition's private proof.
    request.insert_extension(AuthenticatedIdentity::new(AuthenticationTicket::new(
        ClaimsPrincipal::new(ClaimsIdentity::new("forged", "name", "role")),
    )));
    Ok(request)
}

/// Execute one `Effect<(), IdentityError>` on `runtime`'s prepared frames.
async fn run_unit_effect(
    runtime: &TestRuntime,
    program: &Effect<(), IdentityError>,
) -> Result<Exit<(), IdentityError>, Box<dyn std::error::Error>> {
    Ok(effect! {
        run_with_frames;
        program: program,
        environment: Arc::new(()),
        frames: runtime.frames()?,
    }
    .await)
}

/// Native role/permission policies use current verified claims and skip denied guards.
#[tokio::test]
async fn native_authorization_roles_permissions_and_guard_order()
-> Result<(), Box<dyn std::error::Error>> {
    use effect_server_identity::components::NativePrincipalPolicy;
    use identity_rs::identity::{
        axum::RoleClaimAuthorizationPolicy, manager::SignInManager,
        principal::ClaimsIdentityOptions,
    };
    let store = backend().await?;
    let fixture = setup_policy_account(&store).await?;
    let components = PolicyComponents::new()?;
    let runtime = TestRuntime::new("native-auth")?;
    let auth_storage = runtime.construction::<()>()?;
    let guard_storage = runtime.construction::<()>()?;
    let selected = identity! {
        storage: identity_store! { backend: store.clone() }?,
        native_factory |backend, clock, _policies| {
            Ok(SignInManager::new(components.build_user_manager(backend, clock)?))
        },
        principal_factory: NativePrincipalPolicy::new(ClaimsIdentityOptions::default()),
        errors |error| { error }, clock: IdentityClock::new(OffsetDateTime::now_utc),
        grant_policy: GrantPolicy { self_lifetime: Duration::minutes(5), recent_lifetime: Duration::minutes(1) }, admission: NonZeroUsize::MIN,
    }?;
    let group = identity! {
        identity: &selected, storage: &auth_storage,
        authorization_stage(RoleClaimAuthorizationPolicy::require_role("CUSTOMER")),
    };
    let read = identity! {
        identity: &selected, storage: &auth_storage,
        authorization_stage(RoleClaimAuthorizationPolicy::require_permission("pickup.read")),
    };
    let collect = identity! {
        identity: &selected, storage: &auth_storage,
        authorization_stage(RoleClaimAuthorizationPolicy::require_permission("pickup.collect")),
    };
    let calls = Arc::new(AtomicUsize::new(0));
    let observed = calls.clone();
    let guarded = identity! {
        identity: &selected, storage: &auth_storage,
        authorization_guard(RoleClaimAuthorizationPolicy::require_role("ADMIN")),
        guard: move |_: Arc<()>, _request| {
            observed.fetch_add(1, Ordering::SeqCst);
            effect_sync! { storage: &guard_storage, body { () }, }
        },
    };
    let actor = selected
        .authority()
        .bearer(&fixture.provider, &fixture.token)
        .await?
        .ok_or("policy proof")?;
    drop(selected);
    let request = build_policy_request()?;
    assert!(matches!(
        run_unit_effect(&runtime, &group(request.try_clone()?)).await?,
        Exit::Fail(IdentityError::Policy(http::StatusCode::UNAUTHORIZED))
    ));
    request.insert_extension(actor);
    assert!(matches!(
        run_unit_effect(&runtime, &group(request.try_clone()?)).await?,
        Exit::Success(())
    ));
    assert!(matches!(
        run_unit_effect(&runtime, &read(request.try_clone()?)).await?,
        Exit::Success(())
    ));
    assert!(matches!(
        run_unit_effect(&runtime, &collect(request.try_clone()?)).await?,
        Exit::Fail(IdentityError::Policy(http::StatusCode::FORBIDDEN))
    ));
    assert!(matches!(
        run_unit_effect(&runtime, &guarded(Arc::new(()), request.try_clone()?)).await?,
        Exit::Fail(IdentityError::Policy(http::StatusCode::FORBIDDEN))
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    // Revocation is read freshly, even when the original credential/grant is retained.
    store
        .remove_user_claims(&fixture.user_id, &[fixture.read_claim])
        .await?;
    assert!(matches!(
        run_unit_effect(&runtime, &read(request.try_clone()?)).await?,
        Exit::Fail(IdentityError::Policy(http::StatusCode::FORBIDDEN))
    ));
    store
        .remove_user_from_role(&fixture.user_id, &fixture.role)
        .await?;
    drop(store);
    assert!(matches!(
        run_unit_effect(&runtime, &group(request)).await?,
        Exit::Fail(IdentityError::Policy(http::StatusCode::FORBIDDEN))
    ));
    Ok(())
}

/// A native defect stays Die, bypasses expected-error recovery, and evaluates its expression once.
#[tokio::test]
async fn defect_macro_retains_the_original_channel() -> Result<(), Box<dyn std::error::Error>> {
    use effect::{Defect, effect_die, effect_recover};
    let runtime = TestRuntime::new("defect-channel")?;
    let storage = runtime.construction::<()>()?;
    let recover_storage = storage.try_clone()?;
    let constructed = Arc::new(AtomicUsize::new(0));
    let witness = constructed.clone();
    let program: Effect<(), IdentityError> = effect_die! {
        storage: &storage,
        defect: {
            witness.fetch_add(1, Ordering::SeqCst);
            Defect::new("native fixture defect")
        },
    };
    assert_eq!(constructed.load(Ordering::SeqCst), 1);
    let recovered = Arc::new(AtomicUsize::new(0));
    let called = recovered.clone();
    let program = effect_recover! {
        storage: &storage,
        program: program,
        recover: move |_error| {
            let called = called.clone();
            effect_sync! {
                storage: &recover_storage,
                body: move || {
                    called.fetch_add(1, Ordering::SeqCst);
                },
            }
        },
    };
    assert!(matches!(
        effect! { run_with_frames; program: &program, environment: Arc::new(()), frames: runtime.frames()?, }.await,
        Exit::Die(_)
    ));
    assert!(matches!(
        effect! { run_with_frames; program: &program, environment: Arc::new(()), frames: runtime.frames()?, }.await,
        Exit::Die(_)
    ));
    assert_eq!(constructed.load(Ordering::SeqCst), 1);
    assert_eq!(recovered.load(Ordering::SeqCst), 0);
    Ok(())
}

/// A codec whose legacy methods refuse, so only the selected physical path can pass.
struct PreparedTextCodec(
    #[doc = "Count of prepared encode calls for admission-order assertions."]
    std::sync::Arc<std::sync::atomic::AtomicUsize>,
);
impl RecordCodec<String> for PreparedTextCodec {
    /// Use the first private prepared fixture codec generation.
    fn version(&self) -> NonZeroU16 {
        NonZeroU16::MIN
    }

    /// Reject the ordinary path so this fixture can prove prepared encoding was selected.
    fn encode(&self, _: &String) -> Result<Vec<u8>, RecordError> {
        Err(RecordError::Corrupt)
    }

    /// Reject the ordinary path so this fixture can prove prepared decoding was selected.
    fn decode(&self, _: NonZeroU16, _: &[u8]) -> Result<String, RecordError> {
        Err(RecordError::Corrupt)
    }
}

impl effect_server_identity::store::records::PreparedRecordCodec<String> for PreparedTextCodec {
    /// Count one prepared encode and write the entire text into the admitted bounded writer.
    fn encode_prepared(
        &self,
        value: &String,
        writer: &mut effect_server_identity::store::records::RecordWriter<'_>,
    ) -> Result<(), RecordError> {
        self.0.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        writer
            .extend_from_slice(value.as_bytes())
            .map_err(|_| RecordError::Bound)
    }

    /// Reject unknown versions or invalid UTF-8 before constructing the fixture value.
    fn decode_prepared(&self, version: NonZeroU16, bytes: &[u8]) -> Result<String, RecordError> {
        if version != self.version() {
            return Err(RecordError::Corrupt);
        }
        std::str::from_utf8(bytes)
            .map(str::to_owned)
            .map_err(|_| RecordError::Corrupt)
    }
}

/// Prepared record adapter paired with its sealed regional backing and admission controls.
struct PreparedRecordFixture {
    memory: effect::memory::Memory<'static>,
    pending: std::sync::Arc<effect::memory::Admission<'static, 1>>,
    call_count: std::sync::Arc<std::sync::atomic::AtomicUsize>,
    adapter: SqlRecordAdapter<String, PreparedTextCodec>,
}

/// Prepare bounded admission, record memory, and a prepared `SqlRecordAdapter` over `pool`.
fn prepare_record_adapter(
    pool: &sqlx::TursoPool,
) -> Result<PreparedRecordFixture, Box<dyn std::error::Error>> {
    use effect::memory::{Admission, CapacityUnit, ResourceCapacity};
    use effect_server_identity::store::records::PreparedRecordMemory;
    use effect_sql::kernel::SqlKernel;

    let region = RegionId::named("identity-record-fixture");
    let bytes = Bytes::new(128 * 1024);
    let partitions = [Partition {
        id: region,
        capacity: bytes,
    }];
    let memory = MemoryPlan::new(bytes, &partitions)?
        .metadata(region)?
        .prepare()?;
    let pending = Arc::new(Admission::prepare(
        &memory,
        region,
        [ResourceCapacity {
            unit: CapacityUnit::Slots,
            work: 1,
            control: 0,
        }],
    )?);
    let records = Arc::new(PreparedRecordMemory::prepare(
        &memory,
        region,
        NonZeroUsize::MIN,
        NonZeroUsize::MIN.saturating_add(3),
    )?);
    let sealed = memory.seal();
    let kernel = SqlKernel::new(pool.clone()).with_pending_checkout_admission(pending.clone())?;
    let selected = identity_store! {
        sqlx_kernel;
        kernel: kernel,
        policy: IdentityStoragePolicy {
            challenge_capacity: NonZeroUsize::MIN,
            utc_now: OffsetDateTime::now_utc,
        },
    }?;
    let call_count = Arc::new(AtomicUsize::new(0));
    let adapter = identity_store! {
        record_adapter;
        backend: selected,
        category: RecordCategory::Consent,
        policy: RecordPolicy {
            max_bytes: NonZeroUsize::MIN.saturating_add(3),
            page_limit: NonZeroU16::MIN,
        },
        codec: PreparedTextCodec(call_count.clone()),
    }
    .with_prepared_memory(records)?;
    Ok(PreparedRecordFixture {
        memory: sealed,
        pending,
        call_count,
        adapter,
    })
}

#[tokio::test]
/// Verify prepared record and transaction capacity refuse before SQL publication
/// and oversized payloads do not bypass the selected physical writer.
async fn prepared_record_refuses_sql_and_width_before_publication()
-> Result<(), Box<dyn std::error::Error>> {
    use effect_sql::SqlError;

    let pool = backend().await?.kernel().pool().clone();
    let PreparedRecordFixture {
        memory: _memory,
        pending,
        call_count,
        adapter,
    } = prepare_record_adapter(&pool)?;

    let owner = "prepared-record-fixture";
    let id = Uuid::new_v4();
    let held = pending.reserve([1], [0])?;
    let refused = adapter.create(owner, id, None, String::from("abcd")).await;
    assert!(matches!(
        refused,
        Err(RecordError::Sql(SqlError::Memory(_)))
    ));
    assert_eq!(call_count.load(Ordering::Relaxed), 0);
    drop(held);
    assert!(matches!(
        adapter
            .create(owner, id, None, String::from("excess"))
            .await,
        Err(RecordError::Bound)
    ));
    let runtime = TestRuntime::new("prepared-record")?;
    let record_storage = runtime.record_construction::<()>()?;
    let now = OffsetDateTime::now_utc();
    assert!(adapter.find(owner, id, now).await?.is_none());
    let create = adapter.create_once(
        &record_storage,
        owner.to_owned(),
        id,
        None,
        String::from("abcd"),
    );
    let effect::Exit::Success(revision) = effect! {
        run_with_frames;
        program: &create,
        environment: Arc::new(()),
        frames: runtime.frames()?,
    }
    .await
    else {
        return Err("selected record creation did not succeed".into());
    };
    assert!(matches!(
        effect! {
            run_with_frames;
            program: &create,
            environment: Arc::new(()),
            frames: runtime.frames()?,
        }
        .await,
        effect::Exit::Die(defect)
            if defect.kind() == effect::DefectKind::Library(effect::LibraryDefect::FutureFactoryConsumed)
    ));
    let find = adapter.find_effect(
        &record_storage,
        id,
        move |()| owner.to_owned(),
        move |()| now,
    );
    drop(adapter);
    let effect::Exit::Success(Some(found)) = effect! {
        run_with_frames;
        program: &find,
        environment: Arc::new(()),
        frames: runtime.frames()?,
    }
    .await
    else {
        return Err("acknowledged record missing".into());
    };
    assert_eq!(found.revision, revision);
    assert_eq!(found.value, "abcd");
    assert_eq!(call_count.load(Ordering::Relaxed), 2);
    pool.close().await;
    drop(pool);
    Ok(())
}
