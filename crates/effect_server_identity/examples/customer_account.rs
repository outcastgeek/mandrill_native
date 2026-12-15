//! Register Maya, verify her password with native Identity, then save her receipt preference.
//!
//! Run: `CAFE_DATABASE=target/receipt-accounts.db cargo +1.100.0 run -p effect-server-identity --features sqlx-turso --example customer_account`.
//! Expected: `Maya registered, logged in, and saved email_receipts=true.`
//! The native manager enforces its account/password policy, OS-backed password salt,
//! two concurrent password operations and 100,000 hash iterations. The local `SQLx`
//! store holds accounts and the private versioned preference. Each run creates a
//! fresh alias; no HTTP listener, cookie keys, passkeys or external provider is needed.

#[path = "../../effect/examples/support/program_memory.rs"]
/// Shared startup memory and prepared execution support for the runnable example.
mod program_memory;

#[cfg(feature = "sqlx-turso")]
/// Feature-enabled customer account demonstration using explicitly selected Identity services.
mod account {
    use effect::memory::{
        Bytes, FramePool, MemoryPlan, Partition, PreparedMemory, RegionId, RunFrames,
    };
    use effect::{
        Effect, EffectConstruction, Exit, PreparedAdmissionError, PreparedProviderAdmission,
        effect, effect_die, effect_fail, effect_from_option,
    };
    use effect_server_identity::{
        IdentityError, IdentityStoragePolicy, SqlxIdentityStore,
        authority::{
            GrantPolicy, IdentityClock, PermissionDecision, PermissionOperation, PermissionTarget,
        },
        components::{NativePrincipalPolicy, Retained},
        definition::{LoginInput, LoginOutcome, RegistrationInput},
        identity, identity_store,
        store::records::{RecordCategory, RecordCodec, RecordError, RecordPolicy},
    };
    use identity_rs::identity::{
        IdentityOptions, IdentityResult,
        error::DefaultIdentityErrorDescriber,
        manager::{SignInManager, SignInPolicy, UserManager},
        models::{IdentityUser, UserId, UserName},
        normalization::UpperInvariantLookupNormalizer,
        password::{
            DefaultPasswordHasher, DefaultPasswordValidator, OsRandomBytes, PasswordHasherOptions,
        },
        principal::ClaimsIdentityOptions,
        tokens::AuthenticatorTokenProvider,
        validation::DefaultUserValidator,
    };
    use std::{
        alloc::Layout,
        io::Write,
        num::{NonZeroU16, NonZeroUsize},
        sync::Arc,
    };
    use time::{Duration, OffsetDateTime};

    /// Thread-safe boxed error returned across async cleanup boundaries in this example.
    type ExampleError = Box<dyn std::error::Error + Send + Sync>;

    /// Concrete native user manager assembled from the retained example components.
    type AccountUserManager = UserManager<
        SqlxIdentityStore,
        Retained<DefaultUserValidator>,
        Retained<DefaultPasswordHasher<OsRandomBytes>>,
        Retained<DefaultPasswordValidator>,
        Retained<UpperInvariantLookupNormalizer>,
        DefaultIdentityErrorDescriber,
    >;

    /// Concrete native sign-in manager assembled from the retained example components.
    type AccountSignInManager =
        SignInManager<AccountUserManager, Retained<AuthenticatorTokenProvider>>;

    /// Pre-allocated memory, frame pools, and admission backing for the example workflow.
    struct PreparedAccountMemory {
        /// Prepared memory backing sealed once workflow definitions are constructed.
        memory: PreparedMemory<'static>,
        /// Single named region owning the example's partitions.
        region: RegionId,
        /// Regional recipe frames supplied to the `IdentityDefinition`.
        recipes: FramePool<'static>,
        /// Prepared work, cleanup, and cancellation frames for execution.
        run_frames: RunFrames,
        /// Prepared provider admission gate for workflow invocations.
        prepared_admission: PreparedProviderAdmission,
    }

    /// Retained native identity components shared across per-invocation manager builds.
    struct AccountComponents {
        /// Retained native username/account validator.
        validator: Retained<DefaultUserValidator>,
        /// Retained native PBKDF2 password hasher using OS randomness.
        hasher: Retained<DefaultPasswordHasher<OsRandomBytes>>,
        /// Retained native password complexity validator.
        password_validator: Retained<DefaultPasswordValidator>,
        /// Retained native lookup normalizer.
        normalizer: Retained<UpperInvariantLookupNormalizer>,
        /// Retained native authenticator token provider.
        authenticator: Retained<AuthenticatorTokenProvider>,
        /// Retained example sign-in admission policy.
        admission: Retained<AccountAdmission>,
    }

    impl AccountComponents {
        /// Build retained native components with explicit 100,000-iteration hashing.
        fn new() -> Result<Self, ExampleError> {
            Ok(Self {
                validator: Retained::new(DefaultUserValidator::new()),
                hasher: Retained::new(DefaultPasswordHasher::with_options_and_random(
                    PasswordHasherOptions::new(100_000)?,
                    OsRandomBytes,
                )),
                password_validator: Retained::new(DefaultPasswordValidator::new()),
                normalizer: Retained::new(UpperInvariantLookupNormalizer::new()),
                authenticator: Retained::new(AuthenticatorTokenProvider::new()),
                admission: Retained::new(AccountAdmission),
            })
        }

        /// Compose one invocation-scoped native `SignInManager` over `backend` and `clock`.
        fn build_sign_in_manager(
            &self,
            backend: SqlxIdentityStore,
            clock: IdentityClock,
        ) -> Result<AccountSignInManager, IdentityError> {
            let users = UserManager::with_components_and_error_describer(
                backend,
                self.validator.try_clone().map_err(capacity_error)?,
                self.hasher.try_clone().map_err(capacity_error)?,
                self.password_validator
                    .try_clone()
                    .map_err(capacity_error)?,
                self.normalizer.try_clone().map_err(capacity_error)?,
                DefaultIdentityErrorDescriber,
            )
            .with_utc_now(clock.callable())
            .with_password_work_limit(NonZeroUsize::MIN.saturating_add(1))
            .map_err(IdentityError::Native)?
            .with_options(IdentityOptions::default())
            .map_err(IdentityError::Native)?;
            Ok(SignInManager::new(users)
                .with_authenticator_token_provider(
                    self.authenticator.try_clone().map_err(capacity_error)?,
                )
                .with_sign_in_policy(self.admission.try_clone().map_err(capacity_error)?)
                .with_authentication_scheme("Receipt.Account"))
        }
    }

    /// Map regional capacity refusal into `IdentityError` for `EffectConstruction`.
    const fn capacity_error(error: effect::memory::MemoryError) -> IdentityError {
        IdentityError::Admission(PreparedAdmissionError::Memory(error))
    }

    /// Prepare the bounded regional memory, frame pools, and admission gate for the example.
    fn prepare_workflow_memory() -> Result<PreparedAccountMemory, ExampleError> {
        let region = RegionId::named("customer-account");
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
        let recipes = memory.frames(region, 64, frame_layout)?;
        let work = memory.frames(region, 64, frame_layout)?;
        let cleanup = memory.frames(region, 64, frame_layout)?;
        let run_frames =
            RunFrames::new(work, cleanup)?.with_cancellation(&memory, region, 16, 0)?;
        let prepared_admission = PreparedProviderAdmission::prepare(
            &memory,
            region,
            NonZeroUsize::MIN.saturating_add(15),
            0,
        )?;
        Ok(PreparedAccountMemory {
            memory,
            region,
            recipes,
            run_frames,
            prepared_admission,
        })
    }

    /// Construct and initialize the `SQLx` Identity backend over the shared pool.
    async fn initialize_backend(pool: &sqlx::TursoPool) -> Result<SqlxIdentityStore, ExampleError> {
        let backend = identity_store! {
            sqlx; pool: pool.clone(),
            policy: IdentityStoragePolicy {
                challenge_capacity: NonZeroUsize::MIN.saturating_add(15),
                utc_now: OffsetDateTime::now_utc,
            },
        }?;
        identity_store! { initialize; backend: backend, }.await?;
        Ok(backend)
    }

    /// Run the constructed Effect program on the caller's prepared frames.
    async fn run_effect_program(
        program: &Effect<(), IdentityError>,
        run_frames: RunFrames,
    ) -> Result<(), ExampleError> {
        match effect! {
            run_with_frames;
            program: program,
            environment: Arc::new(()),
            frames: run_frames,
        }
        .await
        {
            Exit::Success(()) => Ok(()),
            other @ (Exit::Fail(_)
            | Exit::Die(_)
            | Exit::Interrupted
            | Exit::FinalizationFailed(_)) => {
                Err(format!("account workflow failed: {other:?}").into())
            }
        }
    }

    /// Build the Identity definition and execute registration, login, and preference persistence.
    async fn run_account_workflow(backend: SqlxIdentityStore) -> Result<(), ExampleError> {
        let PreparedAccountMemory {
            memory,
            region,
            recipes,
            run_frames,
            prepared_admission,
        } = prepare_workflow_memory()?;
        let stores = identity_store! {
            backend: backend.clone(),
            accounts: identity_store! {
                atomic_accounts; backend: backend.clone(), token_capacity: NonZeroUsize::MIN.saturating_add(15),
            },
            consent: identity_store! {
                record_adapter; backend: backend, category: RecordCategory::Consent,
                policy: RecordPolicy { max_bytes: NonZeroUsize::MIN.saturating_add(1023), page_limit: NonZeroU16::MIN.saturating_add(15) },
                codec: PreferenceCodec,
            },
        }?;
        let components = AccountComponents::new()?;
        let accounts = identity! {
            storage: stores,
            native_factory |backend, clock, _policies| { components.build_sign_in_manager(backend, clock) },
            grant_policy: GrantPolicy { self_lifetime: Duration::seconds(300), recent_lifetime: Duration::seconds(120) },
            clock: IdentityClock::new(OffsetDateTime::now_utc), errors |error| { error },
            memory: &memory, region: region, prepared_admission: prepared_admission, recipes: recipes,
            principal_factory: NativePrincipalPolicy::new(ClaimsIdentityOptions::default()),
        }?;
        let workflow_identity = accounts.clone();
        let construction: EffectConstruction<(), IdentityError> =
            accounts.construction(capacity_error)?;
        drop(accounts);
        let step_storage = Arc::new(construction.try_clone()?);
        let _memory = memory.seal();
        let program: Effect<(), IdentityError> = effect! {
            storage: &construction;
            let accounts = workflow_identity.clone();
            let step_storage = Arc::clone(&step_storage);
            let name = match UserName::parse(format!("maya-{}", uuid::Uuid::new_v4())) {
                Ok(name) => name,
                Err(error) => effect_die! { storage: &step_storage, defect: effect::Defect::new(format!("customer alias: {error:?}")), }?,
            };
            let registered = identity! {
                identity: &accounts,
                storage: &step_storage,
                register(RegistrationInput {
                    user: IdentityUser::with_user_name(name), password: "Cafe-Demo-Receipt-42!".into(),
                }),
            }?;
            let user_name = effect_from_option! {
                once; storage: &step_storage, value: registered.user_name, missing { IdentityError::Unauthorized },
            }?;
            let login = identity! {
                identity: &accounts,
                storage: &step_storage,
                login(LoginInput {
                    user_name,
                    password: "Cafe-Demo-Receipt-42!".into(), persistent: false, lockout_on_failure: true,
                }),
            }?;
            let actor = match login {
                LoginOutcome::Completed { actor, .. } => actor,
                LoginOutcome::Rejected(_) | LoginOutcome::Pending(_) =>
                    effect_fail! { storage: &step_storage, error: IdentityError::Unauthorized, }?,
            };
            // Scope permits this collection; the per-record rule permits only Maya.
            let scope = identity! {
                identity: &accounts, storage: &step_storage, authorize_once(actor.clone()),
                authorize |actor, authority, _policies| {
                    let permission = authority.permission(&actor, Arc::from("receipts.read"), Arc::from("accounts"), receipt_visibility).await?;
                    authority.scope(permission)
                },
            }?;
            let visible = identity! {
                identity: &accounts, storage: &step_storage, accounts_page(scope, None, NonZeroU16::MIN.saturating_add(15)),
                decide: receipt_visibility,
                allow |actor, target| { Ok(actor == target) },
            }?;
            assert!(visible.accounts.iter().all(|account| account.id == actor.user_id()));
            let preference_id = uuid::Uuid::new_v4();
            identity! {
                identity: &accounts,
                storage: &step_storage,
                update_preferences(actor.clone(), preference_id, None, None, ReceiptPreference { email_receipts: true }),
            }?;
            let saved = identity! { identity: &accounts, storage: &step_storage, preferences(actor, preference_id), }?;
            assert!(saved.is_some_and(|saved| saved.value.email_receipts));
            let written = writeln!(std::io::stdout().lock(), "Maya registered, logged in, and saved email_receipts=true.");
            match written { Ok(()) => (), Err(error) => effect_die! { storage: &step_storage, defect: effect::Defect::from_io(error), }?, };
        };
        run_effect_program(&program, run_frames).await
    }

    /// Native registration/login grant the authority required to persist a preference.
    pub async fn register_and_save() -> Result<(), ExampleError> {
        let pool = sqlx::TursoPool::connect_with(
            sqlx::TursoConnectOptions::new()
                .filename(std::env::var("CAFE_DATABASE")?)
                .create_if_missing(true)
                .pragma("foreign_keys", Some("ON".into())),
        )
        .await?;
        let result = async {
            let backend = initialize_backend(&pool).await?;
            run_account_workflow(backend).await
        }
        .await;
        pool.close().await;
        drop(pool);
        result
    }
    /// One private, versioned preference; it is not a security-account codec.
    #[derive(serde::Serialize, serde::Deserialize)]
    #[serde(deny_unknown_fields)]
    pub struct ReceiptPreference {
        /// Maya's explicit receipt choice.
        pub email_receipts: bool,
    }
    /// Café's selected version-one preference codec.
    pub struct PreferenceCodec;
    impl RecordCodec<ReceiptPreference> for PreferenceCodec {
        /// Stable private document generation.
        fn version(&self) -> NonZeroU16 {
            NonZeroU16::MIN
        }
        /// Encode only the café preference, without native credentials.
        fn encode(&self, value: &ReceiptPreference) -> Result<Vec<u8>, RecordError> {
            serde_json::to_vec(value).map_err(|_| RecordError::Codec("receipt preference".into()))
        }
        /// Reject unknown versions/fields rather than create default consent.
        fn decode(
            &self,
            version: NonZeroU16,
            bytes: &[u8],
        ) -> Result<ReceiptPreference, RecordError> {
            if version != NonZeroU16::MIN {
                return Err(RecordError::Corrupt);
            }
            serde_json::from_slice(bytes).map_err(|_| RecordError::Corrupt)
        }
    }
    /// Native admission still requires successful password/factor/eligibility verification.
    #[derive(Debug)]
    pub struct AccountAdmission;
    impl SignInPolicy for AccountAdmission {
        /// The café accepts currently named accounts; this cannot waive native verification.
        fn allows(&self, user: &IdentityUser) -> Result<bool, IdentityResult> {
            Ok(user.user_name().is_some())
        }
    }
    /// Reusable application policy for the receipt account collection.
    /// The workflow rechecks its stable revision and applies visibility per record.
    async fn receipt_visibility(
        _actor: UserId,
        action: Arc<str>,
        resource: Arc<str>,
    ) -> Result<PermissionDecision, IdentityError> {
        Ok(PermissionDecision {
            allowed: action.as_ref() == "receipts.read" && resource.as_ref() == "accounts",
            revision: uuid::Uuid::from_u128(1),
            expires_at: OffsetDateTime::now_utc() + Duration::seconds(300),
            target: PermissionTarget::Accounts,
            operation: PermissionOperation::AccountsRead,
        })
    }
}

/// The caller owns Tokio; SQL/native cleanup completes before returning.
#[cfg(feature = "sqlx-turso")]
fn main() -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let _backing = program_memory::initialize(64 * 1024 * 1024)?;
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?
        .block_on(account::register_and_save())
}

/// An unavailable optional SQL backend leaves the example inert.
#[cfg(not(feature = "sqlx-turso"))]
fn main() -> Result<(), effect::memory::ProgramAllocatorError> {
    let _backing = program_memory::initialize(64 * 1024 * 1024)?;
    Ok(())
}
