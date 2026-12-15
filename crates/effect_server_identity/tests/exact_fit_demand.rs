//! Exact-fit 0-slack partition and frame demand verification for `effect_server_identity`,
//! plus regression contracts for prepared admission, password concurrency, and UTF-8 codecs.

use effect::PreparedProviderAdmission;
use effect::memory::{Bytes, MemoryError, MemoryPlan, Partition, PreparedMemory, RegionId};
use effect_server_identity::{
    PartitionDemand, components::PreparedIdentityCrypto,
    demand::prepared_provider_admission_partition_demand,
};
use std::num::NonZeroUsize;

/// Prepare a `MemoryPlan` whose `target` partition has EXACTLY `demand.bytes` usable capacity
/// (0 slack bytes), placing `MemoryPlan` metadata in a separate `meta` partition.
fn prepare_exact_partition(
    name: &'static str,
    demand: PartitionDemand,
) -> Result<(PreparedMemory<'static>, RegionId), MemoryError> {
    let meta = RegionId::named("meta");
    let target = RegionId::named(name);
    let align = demand.alignment.max(64);
    let meta_bytes = Bytes::new(64 * 1024);
    let total = meta_bytes.checked_add(demand.bytes)?;
    let memory = MemoryPlan::new(
        total,
        &[
            Partition {
                id: meta,
                capacity: meta_bytes,
            },
            Partition {
                id: target,
                capacity: demand.bytes,
            },
        ],
    )?
    .metadata(meta)?
    .alignment(align)?
    .prepare()?;
    Ok((memory, target))
}

#[test]
fn prepared_provider_admission_fits_exact_partition_demand() -> Result<(), MemoryError> {
    for listeners in [0usize, 1, 4] {
        let demand = prepared_provider_admission_partition_demand(listeners)?;
        let (memory, target) = prepare_exact_partition("admission", demand)?;
        let admission = PreparedProviderAdmission::prepare(
            &memory,
            target,
            NonZeroUsize::MIN.saturating_add(3),
            listeners,
        )?;
        let _retained = admission.try_clone()?;
    }
    Ok(())
}

#[test]
fn prepared_identity_crypto_fits_exact_partition_demand() -> Result<(), Box<dyn std::error::Error>>
{
    for count in [1usize, 4] {
        let managers = NonZeroUsize::new(count).ok_or("nonzero managers")?;
        let demand = PreparedIdentityCrypto::partition_demand(managers)?;
        let (memory, target) = prepare_exact_partition("crypto", demand)?;
        let _crypto = PreparedIdentityCrypto::prepare(&memory, target, managers, managers)?;
    }
    Ok(())
}

#[cfg(feature = "sqlx-turso")]
/// Exact-fit 0-slack `SQLx`, prepared definition, stage, workflow, and codec verification.
mod sqlx_exact_fit {
    use super::{
        Bytes, MemoryError, MemoryPlan, NonZeroUsize, Partition, PreparedIdentityCrypto,
        PreparedProviderAdmission, RegionId, prepare_exact_partition,
        prepared_provider_admission_partition_demand,
    };
    use effect::memory::{BufferView, FramePool, RunFrames};
    use effect::{
        Cancellation, Effect, EffectConstruction, Exit, PreparedAdmissionError, effect, effect_sync,
    };
    use effect_server::{BodyLimit, Reply, Request, RequestEnv, reply};
    use effect_server_identity::{
        IdentityComponents, IdentityDefinition, IdentityError, IdentityOperationDemand,
        IdentityRecipeDemand, IdentityStoragePolicy, SqlxIdentityStore,
        authority::{GrantPolicy, IdentityAuthority, IdentityClock},
        capabilities::{IdentityStores, Missing, Selected},
        components::{
            NativeBrowserPolicy, NativeCookiePolicy, NativePrincipalPolicy, NativeUserComponents,
            PlainUserStore,
        },
        endpoints::{IdentityGroup, PreparedWorkflowGroup},
        identity, identity_store,
        policies::IdentityPolicies,
        store::{
            components::{
                KeyDocument, KeyDocumentCodec, KeyRepository, KeyRingSnapshot, StoredTicketCodec,
            },
            invocation::{InvocationError, PreparedIdentityInvocations, StoreInvocation},
            records::{
                PreparedRecordMemory, RecordCategory, RecordCodec, RecordError, RecordPolicy,
                SqlRecordAdapter,
            },
            schema::PreparedSecurityRecords,
        },
    };
    use identity_rs::identity::{
        IdentityOptions, IdentityResult,
        axum::{RoleClaimAuthorizationPolicy, browser::BrowserSecurityPolicy},
        error::DefaultIdentityErrorDescriber,
        manager::SignInPolicy,
        models::{IdentityUser, NewUser, NormalizedUserName, UserName},
        normalization::UpperInvariantLookupNormalizer,
        password::{
            DefaultPasswordHasher, DefaultPasswordValidator, OsRandomBytes, PasswordHasherOptions,
        },
        principal::ClaimsIdentityOptions,
        store::UserStore,
        ticket::{
            CookieSameSite, CookieSessionManager, CookieSessionOptions, DataProtectionTicketFormat,
            TicketDataFormatOptions, default_ticket_purposes,
        },
        tokens::{
            AuthenticatorTokenProvider, UserTokenProvider,
            data_protection::DataProtectorTokenProvider,
        },
        validation::DefaultUserValidator,
    };
    use std::{alloc::Layout, num::NonZeroU16, sync::Arc};
    use time::{Duration, OffsetDateTime};
    use uuid::Uuid;

    /// Concrete native user/sign-in components type used across exact-fit fixtures.
    type TestComponents = NativeUserComponents<
        PlainUserStore,
        DefaultUserValidator,
        DefaultPasswordHasher<OsRandomBytes>,
        DefaultPasswordValidator,
        UpperInvariantLookupNormalizer,
        DefaultIdentityErrorDescriber,
        AuthenticatorTokenProvider,
        AllowAllPolicy,
    >;

    /// Concrete cookie policy type used by stage exact-fit fixtures.
    type TestCookiePolicy =
        NativeCookiePolicy<CookieSessionManager<DataProtectionTicketFormat<KeyRingSnapshot>>>;

    /// Map regional capacity refusal into `IdentityError`.
    const fn identity_capacity_error(error: MemoryError) -> IdentityError {
        IdentityError::Admission(PreparedAdmissionError::Memory(error))
    }

    /// Map regional capacity refusal into `RecordError`.
    const fn record_capacity_error(error: MemoryError) -> RecordError {
        RecordError::Sql(effect_sql::SqlError::Memory(error))
    }

    /// Map regional capacity refusal into `InvocationError<IdentityError>`.
    const fn invocation_capacity_error(error: MemoryError) -> InvocationError<IdentityError> {
        InvocationError::Storage(effect_sql::SqlError::Memory(error))
    }

    /// Exact-fit 0-slack partitions for constructing and running one `IdentityOperationDemand`.
    struct ExactOperationMemory {
        _memories: Vec<effect::memory::Memory<'static>>,
        recipes: FramePool<'static>,
        run_frames: RunFrames,
    }

    /// Verify that `root.total_partition_demand(1, 1, 0)` fits a single combined 0-slack partition.
    fn verify_combined_partition(root: IdentityOperationDemand) -> Result<(), MemoryError> {
        let combined_demand = root.total_partition_demand(1, 1, 0)?;
        let (memory, region) = prepare_exact_partition("combined-op", combined_demand)?;
        let _recipes = memory.frames(region, root.recipe.frame_count, root.recipe.frame_layout)?;
        let work = memory.frames(region, root.work_frames, root.work_layout)?;
        let cleanup = memory.frames(region, root.cleanup_frames, root.cleanup_layout)?;
        let run_frames = RunFrames::new(work, cleanup)?;
        let _run_frames = if root.detached_cancellations > 0 {
            run_frames.with_cancellation(&memory, region, root.detached_cancellations, 0)?
        } else {
            run_frames
        };
        Ok(())
    }

    impl ExactOperationMemory {
        /// Allocate isolated 0-slack partitions (recipes, work, cleanup, and optional detached
        /// cancellations) sized strictly from `demand`, after verifying the combined single-partition
        /// demand also fits with 0 slack.
        fn prepare(
            demand: IdentityOperationDemand,
            external_cancellation: bool,
        ) -> Result<Self, MemoryError> {
            let root = demand.with_root_run(external_cancellation)?;
            verify_combined_partition(root)?;

            let recipe_demand = root.recipe_partition_demand(1)?;
            let work_demand = root.work_partition_demand(1)?;
            let cleanup_demand = root.cleanup_partition_demand(1)?;
            let cancel_demand = root.cancellation_partition_demand(1, 0)?;

            let (recipe_mem, recipe_region) = prepare_exact_partition("op-recipes", recipe_demand)?;
            let (work_mem, work_region) = prepare_exact_partition("op-work", work_demand)?;
            let (cleanup_mem, cleanup_region) =
                prepare_exact_partition("op-cleanup", cleanup_demand)?;

            let recipes = recipe_mem.frames(
                recipe_region,
                root.recipe.frame_count,
                root.recipe.frame_layout,
            )?;
            let work = work_mem.frames(work_region, root.work_frames, root.work_layout)?;
            let cleanup =
                cleanup_mem.frames(cleanup_region, root.cleanup_frames, root.cleanup_layout)?;
            let mut memories = vec![recipe_mem.seal(), work_mem.seal(), cleanup_mem.seal()];
            let run_frames = RunFrames::new(work, cleanup)?;
            let run_frames = if root.detached_cancellations > 0 {
                let (cancel_mem, cancel_region) =
                    prepare_exact_partition("op-cancel", cancel_demand)?;
                let rf = run_frames.with_cancellation(
                    &cancel_mem,
                    cancel_region,
                    root.detached_cancellations,
                    0,
                )?;
                memories.push(cancel_mem.seal());
                rf
            } else {
                run_frames
            };
            Ok(Self {
                _memories: memories,
                recipes,
                run_frames,
            })
        }

        /// Derive a typed `EffectConstruction` mapping capacity refusals to `IdentityError`.
        fn identity_construction<R: Send + Sync + 'static>(
            &self,
        ) -> Result<EffectConstruction<R, IdentityError>, MemoryError> {
            effect! { construction; pool: &self.recipes, on_capacity: identity_capacity_error, }
        }

        /// Derive a typed `EffectConstruction` mapping capacity refusals to `RecordError`.
        fn record_construction<R: Send + Sync + 'static>(
            &self,
        ) -> Result<EffectConstruction<R, RecordError>, MemoryError> {
            effect! { construction; pool: &self.recipes, on_capacity: record_capacity_error, }
        }

        /// Derive a typed `EffectConstruction` mapping capacity refusals to `InvocationError`.
        fn invocation_construction<R: Send + Sync + 'static>(
            &self,
        ) -> Result<EffectConstruction<R, InvocationError<IdentityError>>, MemoryError> {
            effect! { construction; pool: &self.recipes, on_capacity: invocation_capacity_error, }
        }

        /// Clone the prepared `RunFrames` handle for execution.
        fn frames(&self) -> Result<RunFrames, MemoryError> {
            self.run_frames.try_clone()
        }
    }

    /// Minimal sign-in policy accepting all users for native component construction checks.
    #[derive(Debug)]
    struct AllowAllPolicy;
    impl SignInPolicy for AllowAllPolicy {
        fn allows(&self, _user: &IdentityUser) -> Result<bool, IdentityResult> {
            Ok(true)
        }
    }

    /// Minimal record codec for exact-fit `SqlRecordAdapter` tests.
    struct ByteCodec;
    impl RecordCodec<Vec<u8>> for ByteCodec {
        fn version(&self) -> NonZeroU16 {
            NonZeroU16::MIN
        }
        fn encode(&self, value: &Vec<u8>) -> Result<Vec<u8>, RecordError> {
            Ok(value.clone())
        }
        fn decode(&self, version: NonZeroU16, bytes: &[u8]) -> Result<Vec<u8>, RecordError> {
            if version != NonZeroU16::MIN {
                return Err(RecordError::Corrupt);
            }
            Ok(bytes.to_vec())
        }
    }

    /// Create an isolated initialized `SqlxIdentityStore` in a temp SQLite file.
    async fn isolated_store() -> Result<SqlxIdentityStore, Box<dyn std::error::Error>> {
        let path =
            std::env::temp_dir().join(format!("effect-identity-exact-{}.sqlite", Uuid::new_v4()));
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
                challenge_capacity: NonZeroUsize::MIN.saturating_add(3),
                utc_now: OffsetDateTime::now_utc,
            },
        }?;
        identity_store! { initialize; backend: store, }.await?;
        Ok(store)
    }

    /// Create a validated persisted account for exact-fit stage tests.
    async fn create_account(
        store: &SqlxIdentityStore,
        name: &str,
    ) -> Result<IdentityUser, Box<dyn std::error::Error>> {
        let user = IdentityUser::with_user_name(UserName::parse(name)?).with_normalized_user_name(
            Some(NormalizedUserName::parse(name.to_ascii_uppercase())?),
        )?;
        Ok(store
            .create_user(NewUser::from_aggregate(user, false)?)
            .await?)
    }

    /// Persist a valid XML key document and return its `KeyRingSnapshot`.
    async fn persist_key_ring(
        store: &SqlxIdentityStore,
    ) -> Result<KeyRingSnapshot, Box<dyn std::error::Error>> {
        let keys = KeyRepository::new(
            store.clone(),
            "exact-keys".into(),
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
        Ok(keys.persist(None, KeyDocument::parse(xml)?).await?)
    }

    /// Construct concrete `NativeUserComponents` with the given `password_concurrency`.
    fn make_native_components(
        password_concurrency: NonZeroUsize,
    ) -> Result<TestComponents, Box<dyn std::error::Error>> {
        Ok(NativeUserComponents::new(
            (
                PlainUserStore,
                DefaultUserValidator::new(),
                DefaultPasswordHasher::with_options_and_random(
                    PasswordHasherOptions::new(100_000)?,
                    OsRandomBytes,
                ),
                DefaultPasswordValidator::new(),
                UpperInvariantLookupNormalizer::new(),
                DefaultIdentityErrorDescriber,
            ),
            IdentityOptions::default(),
            || {
                identity_rs::identity::models::AuthenticatorKey::parse("JBSWY3DPEHPK3PXP")
                    .map_err(|_| ())
            },
            password_concurrency,
            AuthenticatorTokenProvider::new(),
            AllowAllPolicy,
            "Exact.Identity".into(),
        )?)
    }

    /// Build a cookie policy over the persisted key ring for cookie-stage exact-fit tests.
    fn make_cookie_policy(key_ring: KeyRingSnapshot) -> Result<TestCookiePolicy, IdentityError> {
        let ticket_format = DataProtectionTicketFormat::with_options(
            key_ring,
            TicketDataFormatOptions::new()
                .with_purposes(default_ticket_purposes("Exact.Auth"))
                .with_ticket_lifespan(std::time::Duration::from_secs(300))
                .with_utc_now(OffsetDateTime::now_utc),
        );
        NativeCookiePolicy::new(
            CookieSessionManager::with_options(
                ticket_format,
                CookieSessionOptions::new()
                    .with_name("exact-auth")
                    .with_secure(false)
                    .with_http_only(true)
                    .with_same_site(CookieSameSite::Strict)
                    .with_utc_now(OffsetDateTime::now_utc),
            ),
            Duration::minutes(5),
            true,
        )
    }

    /// Concrete `IdentityDefinition` parameterized by policy bundle `P`.
    type TestDefinition<P> = IdentityDefinition<
        IdentityStores<SqlxIdentityStore>,
        TestComponents,
        P,
        fn(IdentityError) -> IdentityError,
    >;

    /// Concrete `IdentityDefinition` using the default empty `IdentityPolicies` bundle.
    type PlainTestDefinition = TestDefinition<IdentityPolicies>;

    /// Prepared `IdentityDefinition` + sealed memory backing for stage exact-fit tests.
    struct StageFixture<P> {
        _memory: effect::memory::Memory<'static>,
        store: SqlxIdentityStore,
        key_ring: KeyRingSnapshot,
        access_token: String,
        definition: TestDefinition<P>,
    }

    /// Concrete policy bundle type constructed by `build_stage_fixture`.
    type StagePolicies = IdentityPolicies<
        Missing,
        Missing,
        Missing,
        Missing,
        Missing,
        Selected<NativeBrowserPolicy>,
        Missing,
        Missing,
        Missing,
        Selected<NativePrincipalPolicy>,
        Selected<DataProtectorTokenProvider<KeyRingSnapshot>>,
        Selected<TestCookiePolicy>,
        Missing,
    >;

    /// Concrete `IdentityDefinition` built by `build_stage_fixture`.
    type StageDefinition = TestDefinition<StagePolicies>;

    /// Prepare a full-policy `IdentityDefinition` backed by regional prepared memory.
    async fn build_stage_fixture() -> Result<StageFixture<StagePolicies>, Box<dyn std::error::Error>>
    {
        let store = isolated_store().await?;
        let user = create_account(&store, "ExactUser").await?;
        let key_ring = persist_key_ring(&store).await?;
        let provider = DataProtectorTokenProvider::new(key_ring.clone());
        let access_token = format!(
            "v1.{}.{}",
            user.id(),
            provider
                .generate(identity_rs::identity::tokens::ACCESS_TOKEN_PURPOSE, &user)
                .await?
        );
        let tickets = make_cookie_policy(key_ring.clone())?;
        let browser_policy = NativeBrowserPolicy::new(
            &store,
            vec!["https://cafe.example".into()],
            "exact-auth".into(),
        )?;
        let adm_demand = prepared_provider_admission_partition_demand(0)?;
        let dummy_recipes_demand =
            IdentityRecipeDemand::new(1, Layout::new::<usize>()).partition_demand(1)?;
        let total = Bytes::new(64 * 1024)
            .checked_add(adm_demand.bytes)?
            .checked_add(dummy_recipes_demand.bytes)?;
        let region = RegionId::named("exact-stage-def");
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
        let admission = PreparedProviderAdmission::prepare(
            &memory,
            region,
            NonZeroUsize::MIN.saturating_add(3),
            0,
        )?;
        let recipes = memory.frames(region, 1, Layout::new::<usize>())?;
        let components = make_native_components(NonZeroUsize::MIN)?;
        let definition = identity! {
            storage: identity_store! { backend: store.clone() }?,
            configure_native: components,
            principal_factory: NativePrincipalPolicy::new(ClaimsIdentityOptions::default()),
            tokens: DataProtectorTokenProvider::new(key_ring.clone()),
            tickets: tickets,
            browser: browser_policy,
            errors: std::convert::identity::<IdentityError> as fn(IdentityError) -> IdentityError,
            clock: IdentityClock::new(OffsetDateTime::now_utc),
            grant_policy: GrantPolicy {
                self_lifetime: Duration::minutes(5),
                recent_lifetime: Duration::minutes(1),
            },
            memory: &memory,
            region: region,
            prepared_admission: admission,
            recipes: recipes,
        }?;
        Ok(StageFixture {
            _memory: memory.seal(),
            store,
            key_ring,
            access_token,
            definition,
        })
    }

    #[test]
    fn prepared_identity_invocations_fits_exact_partition_demand() -> Result<(), MemoryError> {
        for count in [1usize, 4] {
            let demand = PreparedIdentityInvocations::partition_demand(count)?;
            let (memory, target) = prepare_exact_partition("invocations", demand)?;
            let _pool = identity_store! {
                invocation_pool;
                memory: &memory,
                region: target,
                capacity: count,
            }?;
        }
        Ok(())
    }

    #[test]
    fn prepared_security_records_fits_exact_partition_demand() -> Result<(), MemoryError> {
        for (slots, bytes) in [(1usize, 13usize), (2, 64)] {
            let slots = NonZeroUsize::new(slots).ok_or(MemoryError::InvalidLayout)?;
            let record_bytes = Bytes::new(bytes);
            let demand = PreparedSecurityRecords::partition_demand(slots, slots, record_bytes)?;
            let (memory, target) = prepare_exact_partition("security-records", demand)?;
            let _pool =
                PreparedSecurityRecords::prepare(&memory, target, slots, slots, record_bytes)?;
        }
        Ok(())
    }

    #[test]
    fn prepared_record_memory_fits_exact_partition_demand() -> Result<(), MemoryError> {
        for (slots, bytes) in [(1usize, 13usize), (2, 64)] {
            let slots = NonZeroUsize::new(slots).ok_or(MemoryError::InvalidLayout)?;
            let bytes = NonZeroUsize::new(bytes).ok_or(MemoryError::InvalidLayout)?;
            let demand = PreparedRecordMemory::partition_demand(slots, bytes)?;
            let (memory, target) = prepare_exact_partition("record-memory", demand)?;
            let _pool = PreparedRecordMemory::prepare(&memory, target, slots, bytes)?;
        }
        Ok(())
    }

    /// Verify a prepared `IdentityDefinition` runs a one-shot no-op invocation in 0 slack.
    async fn verify_noop_once_execution(
        def: &PlainTestDefinition,
    ) -> Result<(), Box<dyn std::error::Error>> {
        fn noop_native<N>(
            _native: N,
            (): (),
            _auth: IdentityAuthority<SqlxIdentityStore>,
            _pol: Arc<IdentityPolicies>,
        ) -> std::future::Ready<Result<(), IdentityError>> {
            std::future::ready(Ok(()))
        }
        let op_demand = def_once_demand(def, &noop_native)?;
        let op_mem = ExactOperationMemory::prepare(op_demand, false)?;
        let storage = op_mem.identity_construction::<()>()?;
        let eff = identity! {
            identity: def,
            storage: &storage,
            invoke_once(()),
            native: noop_native,
        };
        let exit = effect! {
            run_with_frames;
            program: &eff,
            environment: Arc::new(()),
            frames: op_mem.frames()?,
        }
        .await;
        assert!(
            matches!(exit, Exit::Success(())),
            "unexpected exit: {exit:?}"
        );
        Ok(())
    }

    #[tokio::test]
    async fn native_user_components_applies_password_concurrency_two_unconditionally()
    -> Result<(), Box<dyn std::error::Error>> {
        let store = isolated_store().await?;
        let clock = IdentityClock::new(OffsetDateTime::now_utc);
        let grants = GrantPolicy {
            self_lifetime: Duration::minutes(5),
            recent_lifetime: Duration::minutes(1),
        };
        for count in [1usize, 2, 3] {
            let limit = NonZeroUsize::new(count).ok_or("nonzero limit")?;
            let crypto_demand = PreparedIdentityCrypto::partition_demand(limit)?;
            let (memory, target) = prepare_exact_partition("crypto-limit", crypto_demand)?;
            let crypto = Arc::new(PreparedIdentityCrypto::prepare(
                &memory, target, limit, limit,
            )?);
            let _sealed = memory.seal();
            let components = make_native_components(limit)?.with_prepared_crypto(crypto)?;
            // Constructing with password concurrency == 2 must NOT skip `.with_password_work_limit(2)`
            // and must cleanly admit a prepared permit matching `limit`.
            let def = identity! {
                storage: identity_store! { backend: store.clone() }?,
                configure_native: components,
                errors: std::convert::identity::<IdentityError> as fn(IdentityError) -> IdentityError,
                clock: clock,
                grant_policy: grants,
                admission: NonZeroUsize::MIN,
            }?;
            verify_noop_once_execution(&def).await?;
            drop(def);
        }
        Ok(())
    }

    #[tokio::test]
    async fn identity_authority_new_prepared_fits_exact_partition_demand()
    -> Result<(), Box<dyn std::error::Error>> {
        let store = isolated_store().await?;
        let demand = IdentityAuthority::<SqlxIdentityStore>::prepared_partition_demand()?;
        let (memory, target) = prepare_exact_partition("authority", demand)?;
        let authority = IdentityAuthority::new_prepared(
            &memory,
            target,
            store,
            IdentityClock::new(OffsetDateTime::now_utc),
            GrantPolicy {
                self_lifetime: Duration::minutes(5),
                recent_lifetime: Duration::minutes(1),
            },
        )?;
        let _cloned = authority.try_clone()?;
        Ok(())
    }

    /// Verify a prepared invocation token from another definition is rejected with `WrongConfiguration`.
    async fn verify_foreign_token_rejected(
        def: &PlainTestDefinition,
        foreign_token: effect_server_identity::PreparedIdentityInvocation<SqlxIdentityStore>,
    ) -> Result<(), Box<dyn std::error::Error>> {
        fn noop_prepared<N>(
            _native: N,
            (): (),
            _auth: IdentityAuthority<SqlxIdentityStore>,
            _pol: Arc<IdentityPolicies>,
        ) -> std::future::Ready<Result<(), IdentityError>> {
            std::future::ready(Ok(()))
        }
        let op_demand = def_once_demand(def, &noop_prepared)?;
        let op_mem = ExactOperationMemory::prepare(op_demand, false)?;
        let storage = op_mem.identity_construction::<()>()?;
        let rejected = identity! {
            identity: def,
            storage: &storage,
            invoke_prepared_once(foreign_token, ()),
            native: noop_prepared,
        };
        let exit = effect! {
            run_with_frames;
            program: &rejected,
            environment: Arc::new(()),
            frames: op_mem.frames()?,
        }
        .await;
        assert!(
            matches!(exit, Exit::Fail(IdentityError::WrongConfiguration)),
            "unexpected exit: {exit:?}"
        );
        Ok(())
    }

    #[tokio::test]
    #[allow(clippy::significant_drop_tightening)]
    async fn identity_definition_new_prepared_fits_exact_partition_and_fences_tokens()
    -> Result<(), Box<dyn std::error::Error>> {
        let store = isolated_store().await?;
        let grants = GrantPolicy {
            self_lifetime: Duration::minutes(5),
            recent_lifetime: Duration::minutes(1),
        };
        let clock = IdentityClock::new(OffsetDateTime::now_utc);
        let def_demand = PlainTestDefinition::prepared_partition_demand()?;
        let adm_demand = prepared_provider_admission_partition_demand(0)?;
        let recipe_demand =
            IdentityRecipeDemand::new(4, Layout::from_size_align(512, 16)?).partition_demand(1)?;

        let (def_mem, def_region) = prepare_exact_partition("def-core", def_demand)?;
        let (adm_mem, adm_region) = prepare_exact_partition("def-adm", adm_demand)?;
        let (rec_mem, rec_region) = prepare_exact_partition("def-rec", recipe_demand)?;
        let admission =
            PreparedProviderAdmission::prepare(&adm_mem, adm_region, NonZeroUsize::MIN, 0)?;
        let recipes = rec_mem.frames(rec_region, 4, Layout::from_size_align(512, 16)?)?;
        let components1 = make_native_components(NonZeroUsize::MIN)?;
        let def1 = identity! {
            storage: identity_store! { backend: store.clone() }?,
            configure_native: components1,
            errors: std::convert::identity::<IdentityError> as fn(IdentityError) -> IdentityError,
            clock: clock,
            grant_policy: grants,
            memory: &def_mem,
            region: def_region,
            prepared_admission: admission,
            recipes: recipes,
        }?;
        assert!(def1.recipes().is_some());
        let _cloned = def1.try_clone()?;
        let _storage: EffectConstruction<(), IdentityError> =
            def1.construction(identity_capacity_error)?;
        let _sealed = (def_mem.seal(), adm_mem.seal(), rec_mem.seal());

        // Build a second distinct prepared definition and verify cross-definition tokens are rejected.
        let (memory2, region2) = prepare_exact_partition(
            "def2",
            def_demand
                .checked_add(adm_demand)?
                .checked_add(recipe_demand)?,
        )?;
        let admission2 =
            PreparedProviderAdmission::prepare(&memory2, region2, NonZeroUsize::MIN, 0)?;
        let recipes2 = memory2.frames(region2, 4, Layout::from_size_align(512, 16)?)?;
        let components2 = make_native_components(NonZeroUsize::MIN)?;
        let def2 = identity! {
            storage: identity_store! { backend: store }?,
            configure_native: components2,
            errors: std::convert::identity::<IdentityError> as fn(IdentityError) -> IdentityError,
            clock: clock,
            grant_policy: grants,
            memory: &memory2,
            region: region2,
            prepared_admission: admission2,
            recipes: recipes2,
        }?;
        let _sealed2 = memory2.seal();

        let foreign_token = identity! { identity: &def2, reserve_prepared_invocation() }?;
        drop(def2);
        verify_foreign_token_rejected(&def1, foreign_token).await?;
        drop(def1);
        Ok(())
    }

    /// Verify `invoke_frame_demand` fits `invoke` with 0 slack.
    async fn verify_invoke_demand(def: &StageDefinition) -> Result<(), Box<dyn std::error::Error>> {
        fn op_invoke<N>(
            _native: N,
            _env: Arc<()>,
            _auth: IdentityAuthority<SqlxIdentityStore>,
            _pol: Arc<impl Send + Sync + 'static>,
        ) -> std::future::Ready<Result<usize, IdentityError>> {
            std::future::ready(Ok(42))
        }
        let invoke_demand = def_invoke_demand(def, &op_invoke)?;
        let op_mem = ExactOperationMemory::prepare(invoke_demand, false)?;
        let storage = op_mem.identity_construction::<()>()?;
        let eff = identity! { identity: def, storage: &storage, invoke(), native: op_invoke };
        let exit = effect! {
            run_with_frames; program: &eff, environment: Arc::new(()), frames: op_mem.frames()?,
        }
        .await;
        assert!(
            matches!(exit, Exit::Success(42)),
            "unexpected exit: {exit:?}"
        );
        Ok(())
    }

    /// Verify `invoke_scoped_once_frame_demand` fits `authorize_once` with 0 slack.
    async fn verify_scoped_demand(def: &StageDefinition) -> Result<(), Box<dyn std::error::Error>> {
        fn op_scoped(
            input: usize,
            _auth: IdentityAuthority<SqlxIdentityStore>,
            _pol: Arc<impl Send + Sync + 'static>,
        ) -> std::future::Ready<Result<usize, IdentityError>> {
            std::future::ready(Ok(input + 1))
        }
        let scoped_demand = def_scoped_demand(def, &op_scoped)?;
        let op_mem = ExactOperationMemory::prepare(scoped_demand, false)?;
        let storage = op_mem.identity_construction::<()>()?;
        let eff = identity! { identity: def, storage: &storage, authorize_once(7usize), authorize: op_scoped };
        let exit = effect! {
            run_with_frames; program: &eff, environment: Arc::new(()), frames: op_mem.frames()?,
        }
        .await;
        assert!(matches!(exit, Exit::Success(8)));
        Ok(())
    }

    /// Verify `invoke_once_frame_demand` fits `invoke_once` with 0 slack.
    async fn verify_once_demand(def: &StageDefinition) -> Result<(), Box<dyn std::error::Error>> {
        fn op_once<N>(
            _native: N,
            input: usize,
            _auth: IdentityAuthority<SqlxIdentityStore>,
            _pol: Arc<impl Send + Sync + 'static>,
        ) -> std::future::Ready<Result<usize, IdentityError>> {
            std::future::ready(Ok(input * 2))
        }
        let once_demand = def_once_demand(def, &op_once)?;
        let op_mem = ExactOperationMemory::prepare(once_demand, false)?;
        let storage = op_mem.identity_construction::<()>()?;
        let eff =
            identity! { identity: def, storage: &storage, invoke_once(9usize), native: op_once };
        let exit = effect! {
            run_with_frames; program: &eff, environment: Arc::new(()), frames: op_mem.frames()?,
        }
        .await;
        assert!(matches!(exit, Exit::Success(18)));
        Ok(())
    }

    /// Verify `native_http_frame_demand` fits `native_http` with 0 slack.
    async fn verify_native_http_demand(
        def: &StageDefinition,
    ) -> Result<(), Box<dyn std::error::Error>> {
        fn op_http<N>(
            _native: N,
            _req: http::Request<axum::body::Body>,
            _auth: IdentityAuthority<SqlxIdentityStore>,
            _pol: Arc<impl Send + Sync + 'static>,
        ) -> std::future::Ready<Result<http::Response<axum::body::Body>, IdentityError>> {
            std::future::ready(Ok(http::Response::new(axum::body::Body::empty())))
        }
        let http_demand = def_native_http_demand(def, &op_http)?;
        let op_mem = ExactOperationMemory::prepare(http_demand, false)?;
        let storage = op_mem.identity_construction::<()>()?;
        let native_req = Request::from_native(
            http::Request::new(axum::body::Body::empty()),
            Cancellation::try_new()?,
        )?;
        let eff = identity! {
            identity: def,
            storage: &storage,
            native_http(native_req),
            native: op_http,
        };
        let exit = effect! {
            run_with_frames; program: &eff, environment: Arc::new(()), frames: op_mem.frames()?,
        }
        .await;
        assert!(matches!(exit, Exit::Success(_)));
        Ok(())
    }

    #[tokio::test]
    async fn exact_fit_definition_invocations_zero_slack() -> Result<(), Box<dyn std::error::Error>>
    {
        let fixture = build_stage_fixture().await?;
        verify_invoke_demand(&fixture.definition).await?;
        verify_scoped_demand(&fixture.definition).await?;
        verify_once_demand(&fixture.definition).await?;
        verify_native_http_demand(&fixture.definition).await?;
        drop(fixture);
        Ok(())
    }

    /// Build the exact browser security policy used by antiforgery stage checks.
    fn make_stage_browser_policy(
        store: &SqlxIdentityStore,
    ) -> Result<BrowserSecurityPolicy<SqlxIdentityStore>, IdentityError> {
        BrowserSecurityPolicy::new(
            vec!["https://cafe.example".into()],
            store.clone(),
            "exact-auth".into(),
        )
        .map_err(IdentityError::Policy)
    }

    /// Verify `bearer_stage_demand` fits both absent and valid bearer paths with 0 slack.
    async fn verify_bearer_stage(
        fixture: &StageFixture<StagePolicies>,
    ) -> Result<(), Box<dyn std::error::Error>> {
        let bearer_provider = DataProtectorTokenProvider::new(fixture.key_ring.clone());
        let bearer_demand = def_bearer_stage_demand(&fixture.definition, &bearer_provider)?;
        for header in [None, Some(format!("Bearer {}", fixture.access_token))] {
            let op_mem = ExactOperationMemory::prepare(bearer_demand, false)?;
            let storage = op_mem.identity_construction::<()>()?;
            let stage = identity! {
                identity: &fixture.definition,
                storage: &storage,
                bearer_stage(DataProtectorTokenProvider::new(fixture.key_ring.clone())),
            };
            let mut builder = http::Request::builder().uri("/me");
            if let Some(value) = &header {
                builder = builder.header(http::header::AUTHORIZATION, value.as_str());
            }
            let req = Request::from_native(
                builder.body(axum::body::Body::empty())?,
                Cancellation::try_new()?,
            )?;
            let eff = stage(req);
            let exit = effect! {
                run_with_frames; program: &eff, environment: Arc::new(()), frames: op_mem.frames()?,
            }
            .await;
            assert!(
                matches!(exit, Exit::Success(ok) if ok == header.is_some()),
                "unexpected exit: {exit:?}"
            );
        }
        Ok(())
    }

    /// Verify `antiforgery_stage_demand` fits safe GET and unsafe POST paths with 0 slack.
    async fn verify_antiforgery_stage(
        fixture: &StageFixture<StagePolicies>,
    ) -> Result<(), Box<dyn std::error::Error>> {
        let sample_browser = make_stage_browser_policy(&fixture.store)?;
        let af_demand = def_antiforgery_stage_demand(&fixture.definition, &sample_browser)?;
        drop(sample_browser);
        for method in [http::Method::GET, http::Method::POST] {
            let op_mem = ExactOperationMemory::prepare(af_demand, false)?;
            let storage = op_mem.identity_construction::<()>()?;
            let stage = identity! {
                identity: &fixture.definition,
                storage: &storage,
                antiforgery_stage(make_stage_browser_policy(&fixture.store)?),
            };
            let req = Request::from_native(
                http::Request::builder()
                    .method(method.clone())
                    .uri("/mutate")
                    .body(axum::body::Body::empty())?,
                Cancellation::try_new()?,
            )?;
            let eff = stage(req);
            let exit = effect! {
                run_with_frames; program: &eff, environment: Arc::new(()), frames: op_mem.frames()?,
            }
            .await;
            if method == http::Method::GET {
                assert!(matches!(exit, Exit::Success(true)));
            } else {
                assert!(matches!(exit, Exit::Fail(IdentityError::Unauthorized)));
            }
        }
        Ok(())
    }

    /// Verify `authorization_stage_demand` fits anonymous and authenticated paths with 0 slack.
    async fn verify_authorization_stage(
        fixture: &StageFixture<StagePolicies>,
    ) -> Result<(), Box<dyn std::error::Error>> {
        let bearer_provider = DataProtectorTokenProvider::new(fixture.key_ring.clone());
        let authz_demand =
            def_authorization_stage_demand::<_, _, _, _, RoleClaimAuthorizationPolicy>(
                &fixture.definition,
            )?;
        let actor = fixture
            .definition
            .authority()
            .bearer(&bearer_provider, &fixture.access_token)
            .await?
            .ok_or("exact actor")?;
        for with_actor in [false, true] {
            let op_mem = ExactOperationMemory::prepare(authz_demand, false)?;
            let storage = op_mem.identity_construction::<()>()?;
            let stage = identity! {
                identity: &fixture.definition,
                storage: &storage,
                authorization_stage(RoleClaimAuthorizationPolicy::require_role("CUSTOMER")),
            };
            let req = Request::from_native(
                http::Request::builder()
                    .uri("/protected")
                    .body(axum::body::Body::empty())?,
                Cancellation::try_new()?,
            )?;
            if with_actor {
                req.insert_extension(actor.clone());
            }
            let eff = stage(req);
            let exit = effect! {
                run_with_frames; program: &eff, environment: Arc::new(()), frames: op_mem.frames()?,
            }
            .await;
            if with_actor {
                assert!(matches!(
                    exit,
                    Exit::Fail(IdentityError::Policy(http::StatusCode::FORBIDDEN))
                ));
            } else {
                assert!(matches!(
                    exit,
                    Exit::Fail(IdentityError::Policy(http::StatusCode::UNAUTHORIZED))
                ));
            }
        }
        Ok(())
    }

    #[tokio::test]
    async fn exact_fit_definition_stages_zero_slack() -> Result<(), Box<dyn std::error::Error>> {
        let fixture = build_stage_fixture().await?;
        verify_bearer_stage(&fixture).await?;
        verify_antiforgery_stage(&fixture).await?;
        verify_authorization_stage(&fixture).await?;
        drop(fixture);
        Ok(())
    }

    /// Verify `cookie_stage_demand` fits absent and admitted cookie paths with 0 slack.
    async fn verify_cookie_stage(def: &StageDefinition) -> Result<(), Box<dyn std::error::Error>> {
        let cookie_demand = def_cookie_stage_demand(def)?;
        for cookie_header in [None, Some("exact-auth=invalid-ticket")] {
            let op_mem = ExactOperationMemory::prepare(cookie_demand, false)?;
            let storage = op_mem.identity_construction::<()>()?;
            let stage = identity! {
                identity: def,
                storage: &storage,
                prepared_cookie_stage(NonZeroUsize::MIN.saturating_add(511)),
            };
            let mut builder = http::Request::builder().uri("/session");
            if let Some(header) = cookie_header {
                builder = builder.header(http::header::COOKIE, header);
            }
            let req = Request::from_native(
                builder.body(axum::body::Body::empty())?,
                Cancellation::try_new()?,
            )?;
            let eff = stage(req);
            let exit = effect! {
                run_with_frames; program: &eff, environment: Arc::new(()), frames: op_mem.frames()?,
            }
            .await;
            assert!(
                matches!(exit, Exit::Success(false)),
                "unexpected exit: {exit:?}"
            );
        }
        Ok(())
    }

    /// Verify `prepared_bearer_stage_demand` fits absent and valid bearer paths with 0 slack.
    async fn verify_prepared_bearer_stage(
        fixture: &StageFixture<StagePolicies>,
    ) -> Result<(), Box<dyn std::error::Error>> {
        let prep_bearer_demand = def_prepared_bearer_stage_demand(&fixture.definition)?;
        for header in [None, Some(format!("Bearer {}", fixture.access_token))] {
            let op_mem = ExactOperationMemory::prepare(prep_bearer_demand, false)?;
            let storage = op_mem.identity_construction::<()>()?;
            let stage = identity! {
                identity: &fixture.definition,
                storage: &storage,
                prepared_bearer_stage(NonZeroUsize::MIN.saturating_add(4095)),
            };
            let mut builder = http::Request::builder().uri("/api");
            if let Some(value) = &header {
                builder = builder.header(http::header::AUTHORIZATION, value.as_str());
            }
            let req = Request::from_native(
                builder.body(axum::body::Body::empty())?,
                Cancellation::try_new()?,
            )?;
            let eff = stage(req);
            let exit = effect! {
                run_with_frames; program: &eff, environment: Arc::new(()), frames: op_mem.frames()?,
            }
            .await;
            assert!(
                matches!(exit, Exit::Success(ok) if ok == header.is_some()),
                "unexpected exit: {exit:?}"
            );
        }
        Ok(())
    }

    /// Verify `selected_antiforgery_stage_demand` fits safe GET and unsafe POST paths with 0 slack.
    async fn verify_selected_antiforgery_stage(
        def: &StageDefinition,
    ) -> Result<(), Box<dyn std::error::Error>> {
        let sel_af_demand = def_selected_antiforgery_stage_demand(def)?;
        for method in [http::Method::GET, http::Method::POST] {
            let op_mem = ExactOperationMemory::prepare(sel_af_demand, false)?;
            let storage = op_mem.identity_construction::<()>()?;
            let stage = identity! {
                identity: def,
                storage: &storage,
                selected_antiforgery_stage(),
            };
            let req = Request::from_native(
                http::Request::builder()
                    .method(method.clone())
                    .uri("/mutate")
                    .body(axum::body::Body::empty())?,
                Cancellation::try_new()?,
            )?;
            let eff = stage(req);
            let exit = effect! {
                run_with_frames; program: &eff, environment: Arc::new(()), frames: op_mem.frames()?,
            }
            .await;
            if method == http::Method::GET {
                assert!(matches!(exit, Exit::Success(true)));
            } else {
                assert!(matches!(exit, Exit::Fail(IdentityError::Unauthorized)));
            }
        }
        Ok(())
    }

    #[tokio::test]
    async fn exact_fit_workflow_stages_zero_slack() -> Result<(), Box<dyn std::error::Error>> {
        let fixture = build_stage_fixture().await?;
        verify_cookie_stage(&fixture.definition).await?;
        verify_prepared_bearer_stage(&fixture).await?;
        verify_selected_antiforgery_stage(&fixture.definition).await?;
        drop(fixture);
        Ok(())
    }

    /// Compute exact operation demand for `PreparedWorkflowGroup` with or without a route guard.
    fn workflow_group_demand(
        def: &Arc<PlainTestDefinition>,
        with_guard: bool,
    ) -> Result<IdentityOperationDemand, MemoryError> {
        let sync_leaf_unit = IdentityOperationDemand {
            recipe: IdentityRecipeDemand::new(
                1,
                Layout::new::<(fn(MemoryError) -> IdentityError,)>(),
            ),
            work_frames: IdentityOperationDemand::SYNC_LEAF_WORK_FRAMES,
            work_layout: Effect::<(), IdentityError, RequestEnv<()>>::sync_execution_layout()?,
            cleanup_frames: 0,
            cleanup_layout: Layout::new::<()>(),
            detached_cancellations: 0,
        };
        let sync_leaf_reply = IdentityOperationDemand {
            recipe: IdentityRecipeDemand::new(
                1,
                Layout::new::<(fn(MemoryError) -> IdentityError,)>(),
            ),
            work_frames: IdentityOperationDemand::SYNC_LEAF_WORK_FRAMES,
            work_layout: Effect::<
                Reply<IdentityError, RequestEnv<()>>,
                IdentityError,
                RequestEnv<()>,
            >::sync_execution_layout()?,
            cleanup_frames: 0,
            cleanup_layout: Layout::new::<()>(),
            detached_cancellations: 0,
        };
        let callback_layout = Layout::new::<EffectConstruction<RequestEnv<()>, IdentityError>>();
        if with_guard {
            pwg_demand_with(
                def,
                &[
                    callback_layout,
                    callback_layout,
                    callback_layout,
                    callback_layout,
                ],
                Some(sync_leaf_unit),
                sync_leaf_unit,
                sync_leaf_unit,
                sync_leaf_reply,
            )
        } else {
            let base = pwg_demand(def)?;
            Ok(IdentityOperationDemand {
                recipe: IdentityRecipeDemand::new(
                    base.recipe.frame_count,
                    Layout::from_size_align(
                        base.recipe.frame_layout.size().max(callback_layout.size()),
                        base.recipe
                            .frame_layout
                            .align()
                            .max(callback_layout.align()),
                    )
                    .map_err(|_| MemoryError::InvalidLayout)?
                    .pad_to_align(),
                ),
                ..base
            })
        }
    }

    /// Build a `PreparedWorkflowGroup` (optionally guarded) inside 0-slack exact-fit memory.
    #[allow(clippy::significant_drop_tightening)]
    fn verify_prepared_workflow_group(
        def: &Arc<PlainTestDefinition>,
        with_guard: bool,
    ) -> Result<(), Box<dyn std::error::Error>> {
        let demand = workflow_group_demand(def, with_guard)?;
        let op_mem = ExactOperationMemory::prepare(demand, false)?;
        let storage = op_mem.identity_construction::<RequestEnv<()>>()?;
        let input_storage = storage.try_clone()?;
        let workflow_storage = storage.try_clone()?;
        let render_storage = storage.try_clone()?;
        let group = PreparedWorkflowGroup::<
            PlainTestDefinition,
            SqlxIdentityStore,
            (),
            (),
            IdentityError,
            RequestEnv<()>,
        >::new(
            &storage,
            (http::Method::POST, "/submit".into()),
            BodyLimit::new(NonZeroUsize::MIN.saturating_add(63)),
            move |_input| effect_sync! { storage: &input_storage, body: || (), },
            move |_def, _inv, ()| effect_sync! { storage: &workflow_storage, body: || (), },
            move |(), output| {
                let view = BufferView::new(output.share());
                effect_sync! {
                    once;
                    storage: &render_storage,
                    body: move || {
                        reply! { lease(view, http::HeaderValue::from_static("text/plain")); }
                    },
                }
            },
        )?;
        let group = if with_guard {
            let guard_storage = storage.try_clone()?;
            group.with_guard(&storage, move |_def, _req| {
                effect_sync! { storage: &guard_storage, body: || (), }
            })?
        } else {
            group
        };
        let _router = group.build(&storage, Arc::clone(def))?;
        Ok(())
    }

    #[tokio::test]
    async fn exact_fit_prepared_workflow_group_without_and_with_guard()
    -> Result<(), Box<dyn std::error::Error>> {
        let store = isolated_store().await?;
        let adm_demand = prepared_provider_admission_partition_demand(0)?;
        let dummy_rec = IdentityRecipeDemand::new(1, Layout::new::<usize>()).partition_demand(1)?;
        let total = Bytes::new(64 * 1024)
            .checked_add(adm_demand.bytes)?
            .checked_add(dummy_rec.bytes)?;
        let def_region = RegionId::named("pwg-def");
        let def_mem = MemoryPlan::new(
            total,
            &[Partition {
                id: def_region,
                capacity: total,
            }],
        )?
        .metadata(def_region)?
        .alignment(64)?
        .prepare()?;
        let admission =
            PreparedProviderAdmission::prepare(&def_mem, def_region, NonZeroUsize::MIN, 0)?;
        let def_recipes = def_mem.frames(def_region, 1, Layout::new::<usize>())?;
        let pwg_components = make_native_components(NonZeroUsize::MIN)?;
        let def = Arc::new(identity! {
            storage: identity_store! { backend: store }?,
            configure_native: pwg_components,
            errors: std::convert::identity::<IdentityError> as fn(IdentityError) -> IdentityError,
            clock: IdentityClock::new(OffsetDateTime::now_utc),
            grant_policy: GrantPolicy {
                self_lifetime: Duration::minutes(5),
                recent_lifetime: Duration::minutes(1),
            },
            memory: &def_mem,
            region: def_region,
            prepared_admission: admission,
            recipes: def_recipes,
        }?);
        let _def_mem = def_mem.seal();

        for with_guard in [false, true] {
            verify_prepared_workflow_group(&def, with_guard)?;
        }
        drop(def);
        Ok(())
    }

    /// Verify `StoreInvocation::frame_demand` fits `store::invocation::invoke` with 0 slack.
    async fn verify_store_invocation(
        store: &SqlxIdentityStore,
    ) -> Result<(), Box<dyn std::error::Error>> {
        fn select_store(store: &SqlxIdentityStore) -> SqlxIdentityStore {
            store.clone()
        }
        fn store_op(
            _env: Arc<SqlxIdentityStore>,
            _store: SqlxIdentityStore,
        ) -> std::future::Ready<Result<usize, IdentityError>> {
            std::future::ready(Ok(77))
        }
        let inv_demand = StoreInvocation::frame_demand::<
            usize,
            IdentityError,
            SqlxIdentityStore,
            fn(&SqlxIdentityStore) -> SqlxIdentityStore,
            fn(
                Arc<SqlxIdentityStore>,
                SqlxIdentityStore,
            ) -> std::future::Ready<Result<usize, IdentityError>>,
            std::future::Ready<Result<usize, IdentityError>>,
        >()?;
        let op_mem = ExactOperationMemory::prepare(inv_demand, false)?;
        let storage = op_mem.invocation_construction::<SqlxIdentityStore>()?;
        let eff = effect_server_identity::store::invocation::invoke(
            &storage,
            select_store as fn(&SqlxIdentityStore) -> SqlxIdentityStore,
            store_op
                as fn(
                    Arc<SqlxIdentityStore>,
                    SqlxIdentityStore,
                ) -> std::future::Ready<Result<usize, IdentityError>>,
        );
        let exit = effect! {
            run_with_frames;
            program: &eff,
            environment: Arc::new(store.clone()),
            frames: op_mem.frames()?,
        }
        .await;
        assert!(
            matches!(exit, Exit::Success(77)),
            "unexpected exit: {exit:?}"
        );
        Ok(())
    }

    /// Verify `SqlRecordAdapter::frame_demand` fits `create_once` and `find_effect` with 0 slack.
    async fn verify_sql_record_adapter(
        store: SqlxIdentityStore,
    ) -> Result<(), Box<dyn std::error::Error>> {
        fn owner_fn<T>(_: &T) -> String {
            String::from("exact-owner")
        }
        fn now_fn<T>(_: &T) -> OffsetDateTime {
            OffsetDateTime::now_utc()
        }
        let rec_demand = SqlRecordAdapter::<Vec<u8>, ByteCodec>::frame_demand::<
            (),
            fn(&()) -> String,
            fn(&()) -> OffsetDateTime,
        >()?;
        let adapter = identity_store! {
            record_adapter;
            backend: store,
            category: RecordCategory::Consent,
            policy: RecordPolicy {
                max_bytes: NonZeroUsize::MIN.saturating_add(255),
                page_limit: NonZeroU16::MIN,
            },
            codec: ByteCodec,
        };
        let record_id = Uuid::new_v4();

        let create_mem = ExactOperationMemory::prepare(rec_demand, false)?;
        let create_storage = create_mem.record_construction::<()>()?;
        let create_eff = adapter.create_once(
            &create_storage,
            String::from("exact-owner"),
            record_id,
            None,
            vec![1, 2, 3],
        );
        let create_exit = effect! {
            run_with_frames;
            program: &create_eff,
            environment: Arc::new(()),
            frames: create_mem.frames()?,
        }
        .await;
        let Exit::Success(revision) = create_exit else {
            return Err(format!("create_once failed: {create_exit:?}").into());
        };

        let find_mem = ExactOperationMemory::prepare(rec_demand, false)?;
        let find_storage = find_mem.record_construction::<()>()?;
        let find_eff = adapter.find_effect(
            &find_storage,
            record_id,
            owner_fn::<()> as fn(&()) -> String,
            now_fn::<()> as fn(&()) -> OffsetDateTime,
        );
        drop(adapter);
        let find_exit = effect! {
            run_with_frames;
            program: &find_eff,
            environment: Arc::new(()),
            frames: find_mem.frames()?,
        }
        .await;
        let Exit::Success(Some(found)) = find_exit else {
            return Err("find_effect did not return Some(record)".into());
        };
        assert_eq!(found.revision, revision);
        assert_eq!(found.value, vec![1, 2, 3]);
        Ok(())
    }

    #[tokio::test]
    async fn exact_fit_store_invocation_and_sql_record_adapter()
    -> Result<(), Box<dyn std::error::Error>> {
        let store = isolated_store().await?;
        verify_store_invocation(&store).await?;
        verify_sql_record_adapter(store).await
    }

    #[test]
    fn key_and_ticket_codecs_reject_invalid_utf8_before_owning() {
        let invalid = [0xff_u8, 0xfe, 0xfd];
        assert!(matches!(
            KeyDocumentCodec.decode(NonZeroU16::MIN, &invalid),
            Err(RecordError::Corrupt)
        ));
        assert!(matches!(
            StoredTicketCodec.decode(NonZeroU16::MIN, &invalid),
            Err(RecordError::Corrupt)
        ));
    }

    // Type-witness helpers forwarding concrete definition types to static demand calculators.
    fn def_invoke_demand<S, C, P, M, A, F, Fut>(
        _: &IdentityDefinition<S, C, P, M>,
        _: &F,
    ) -> Result<IdentityOperationDemand, MemoryError>
    where
        S: effect_server_identity::capabilities::StoreSelection,
        C: IdentityComponents<S::Backend, P>,
        P: Send + Sync + 'static,
        M: Fn(IdentityError) -> IdentityError + Send + Sync + 'static,
        A: Send + 'static,
        F: Fn(C::Native, Arc<()>, IdentityAuthority<S::Backend>, Arc<P>) -> Fut
            + Send
            + Sync
            + 'static,
        Fut: std::future::Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        IdentityDefinition::<S, C, P, M>::invoke_frame_demand::<A, IdentityError, (), F, Fut>()
    }

    fn def_scoped_demand<S, C, P, M, I, A, F, Fut>(
        _: &IdentityDefinition<S, C, P, M>,
        _: &F,
    ) -> Result<IdentityOperationDemand, MemoryError>
    where
        S: effect_server_identity::capabilities::StoreSelection,
        C: Send + Sync + 'static,
        P: Send + Sync + 'static,
        M: Fn(IdentityError) -> IdentityError + Send + Sync + 'static,
        I: Send + 'static,
        A: Send + 'static,
        F: Fn(I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
        Fut: std::future::Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        IdentityDefinition::<S, C, P, M>::invoke_scoped_once_frame_demand::<
            I,
            A,
            IdentityError,
            (),
            F,
            Fut,
        >()
    }

    fn def_once_demand<S, C, P, M, I, A, F, Fut>(
        _: &IdentityDefinition<S, C, P, M>,
        _: &F,
    ) -> Result<IdentityOperationDemand, MemoryError>
    where
        S: effect_server_identity::capabilities::StoreSelection,
        C: IdentityComponents<S::Backend, P>,
        P: Send + Sync + 'static,
        M: Fn(IdentityError) -> IdentityError + Send + Sync + 'static,
        I: Send + 'static,
        A: Send + 'static,
        F: Fn(C::Native, I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
        Fut: std::future::Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        IdentityDefinition::<S, C, P, M>::invoke_once_frame_demand::<I, A, IdentityError, (), F, Fut>(
        )
    }

    fn def_native_http_demand<S, C, P, M, F, Fut>(
        _: &IdentityDefinition<S, C, P, M>,
        _: &F,
    ) -> Result<IdentityOperationDemand, MemoryError>
    where
        S: effect_server_identity::capabilities::StoreSelection,
        C: IdentityComponents<S::Backend, P>,
        P: Send + Sync + 'static,
        M: Fn(IdentityError) -> IdentityError + Send + Sync + 'static,
        F: Fn(
                C::Native,
                http::Request<axum::body::Body>,
                IdentityAuthority<S::Backend>,
                Arc<P>,
            ) -> Fut
            + Send
            + Sync
            + 'static,
        Fut: std::future::Future<Output = Result<http::Response<axum::body::Body>, IdentityError>>
            + Send
            + 'static,
    {
        IdentityDefinition::<S, C, P, M>::native_http_frame_demand::<IdentityError, (), F, Fut>()
    }

    fn def_bearer_stage_demand<S, C, P, M, T>(
        _: &IdentityDefinition<S, C, P, M>,
        _: &T,
    ) -> Result<IdentityOperationDemand, MemoryError>
    where
        S: effect_server_identity::capabilities::StoreSelection,
        C: Send + Sync + 'static,
        P: Send + Sync + 'static,
        M: Fn(IdentityError) -> IdentityError + Send + Sync + 'static,
        T: UserTokenProvider<IdentityUser> + 'static,
    {
        IdentityDefinition::<S, C, P, M>::bearer_stage_demand::<IdentityError, (), T>()
    }

    fn def_antiforgery_stage_demand<S, C, P, M, B>(
        _: &IdentityDefinition<S, C, P, M>,
        _: &B,
    ) -> Result<IdentityOperationDemand, MemoryError>
    where
        S: effect_server_identity::capabilities::StoreSelection,
        C: Send + Sync + 'static,
        P: Send + Sync + 'static,
        M: Fn(IdentityError) -> IdentityError + Send + Sync + 'static,
        B: identity_rs::identity::axum::browser::BrowserRequestSecurity,
    {
        IdentityDefinition::<S, C, P, M>::antiforgery_stage_demand::<IdentityError, (), B>()
    }

    fn def_authorization_stage_demand<S, C, P, M, A>(
        _: &IdentityDefinition<S, C, P, M>,
    ) -> Result<IdentityOperationDemand, MemoryError>
    where
        S: effect_server_identity::capabilities::StoreSelection,
        C: IdentityComponents<S::Backend, P>,
        C::Native: identity_rs::identity::manager::SignInService,
        <C::Native as identity_rs::identity::manager::SignInService>::UserManager:
            identity_rs::identity::manager::UserLifecycleManager,
        P: effect_server_identity::policies::PrincipalSelection + Send + Sync + 'static,
        P::Principal: effect_server_identity::components::PrincipalComponents<
                <C::Native as identity_rs::identity::manager::SignInService>::UserManager,
            >,
        M: Fn(IdentityError) -> IdentityError + Send + Sync + 'static,
        A: identity_rs::identity::axum::AuthorizationPolicy + 'static,
    {
        IdentityDefinition::<S, C, P, M>::authorization_stage_demand::<IdentityError, (), A>()
    }

    fn def_cookie_stage_demand<S, C, P, M>(
        _: &IdentityDefinition<S, C, P, M>,
    ) -> Result<IdentityOperationDemand, MemoryError>
    where
        S: effect_server_identity::capabilities::StoreSelection,
        C: IdentityComponents<S::Backend, P>,
        C::Native: identity_rs::identity::manager::SignInService,
        <C::Native as identity_rs::identity::manager::SignInService>::UserManager:
            identity_rs::identity::principal::security_stamp::SecurityStampUserAccessor,
        P: effect_server_identity::policies::TicketSelection
            + effect_server_identity::policies::PrincipalSelection
            + Send
            + Sync
            + 'static,
        P::Service: identity_rs::identity::ticket::CookieSessionService,
        P::Principal: effect_server_identity::components::PrincipalComponents<
                <C::Native as identity_rs::identity::manager::SignInService>::UserManager,
            >,
        M: Fn(IdentityError) -> IdentityError + Send + Sync + 'static,
    {
        IdentityDefinition::<S, C, P, M>::cookie_stage_demand::<IdentityError, ()>()
    }

    fn def_prepared_bearer_stage_demand<S, C, P, M>(
        _: &IdentityDefinition<S, C, P, M>,
    ) -> Result<IdentityOperationDemand, MemoryError>
    where
        S: effect_server_identity::capabilities::StoreSelection,
        C: IdentityComponents<S::Backend, P>,
        C::Native: identity_rs::identity::manager::SignInService,
        <C::Native as identity_rs::identity::manager::SignInService>::UserManager:
            identity_rs::identity::manager::UserLifecycleManager,
        P: effect_server_identity::policies::TokenSelection + Send + Sync + 'static,
        P::Provider: UserTokenProvider<IdentityUser>,
        M: Fn(IdentityError) -> IdentityError + Send + Sync + 'static,
    {
        IdentityDefinition::<S, C, P, M>::prepared_bearer_stage_demand::<IdentityError, ()>()
    }

    fn def_selected_antiforgery_stage_demand<S, C, P, M>(
        _: &IdentityDefinition<S, C, P, M>,
    ) -> Result<IdentityOperationDemand, MemoryError>
    where
        S: effect_server_identity::capabilities::StoreSelection,
        C: IdentityComponents<S::Backend, P>,
        P: effect_server_identity::policies::BrowserSelection + Send + Sync + 'static,
        P::Browser: effect_server_identity::components::BrowserComponents<S::Backend>,
        M: Fn(IdentityError) -> IdentityError + Send + Sync + 'static,
    {
        IdentityDefinition::<S, C, P, M>::selected_antiforgery_stage_demand::<IdentityError, ()>()
    }

    fn pwg_demand<S, C, P, M>(
        _: &Arc<IdentityDefinition<S, C, P, M>>,
    ) -> Result<IdentityOperationDemand, MemoryError>
    where
        S: effect_server_identity::capabilities::StoreSelection,
        C: IdentityComponents<S::Backend, P>,
        P: Send + Sync + 'static,
        M: Fn(IdentityError) -> IdentityError + Send + Sync + 'static,
    {
        PreparedWorkflowGroup::<
            IdentityDefinition<S, C, P, M>,
            S::Backend,
            (),
            (),
            IdentityError,
            RequestEnv<()>,
        >::frame_demand()
    }

    fn pwg_demand_with<S, C, P, M>(
        _: &Arc<IdentityDefinition<S, C, P, M>>,
        callback_layouts: &[Layout],
        guard: Option<IdentityOperationDemand>,
        input: IdentityOperationDemand,
        workflow: IdentityOperationDemand,
        render: IdentityOperationDemand,
    ) -> Result<IdentityOperationDemand, MemoryError>
    where
        S: effect_server_identity::capabilities::StoreSelection,
        C: IdentityComponents<S::Backend, P>,
        P: Send + Sync + 'static,
        M: Fn(IdentityError) -> IdentityError + Send + Sync + 'static,
    {
        PreparedWorkflowGroup::<
            IdentityDefinition<S, C, P, M>,
            S::Backend,
            (),
            (),
            IdentityError,
            RequestEnv<()>,
        >::frame_demand_with(callback_layouts, guard, input, workflow, render)
    }
}
