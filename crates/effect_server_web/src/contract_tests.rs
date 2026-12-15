//! Fixed V06 Web contract cases. Core cache fencing and rate-store semantics are
//! credited to their existing suites; these cases cover Web policy/owner adaptation.

use crate::{
    WebError,
    admission::{AdmissionClass, Maintenance, MaintenanceMode, RetryAfter, SessionAdmission},
    availability::{AvailabilityError, ProbeDeadlines, ProbeRole, SignalState},
    csp::{CspDirective, CspSource, CspSources, ResponseNonce},
    localization::{
        CatalogDefinition, CatalogLimits, CatalogResource, CatalogSelection, Contract, CultureId,
        CultureSet, LocalizationError, Message, MessageContract, MissingMessage, NamedArgument,
    },
    output_cache::{
        FiniteOutputPolicy, FiniteSource, OutputCache, OutputCacheDefinition, OutputPartition,
        RootOutputCache,
    },
    security::{ForwardedHeader, Security, TrustedForwarding},
};
use crate::{
    availability, csp, effect_future, effect_map, effect_scope, effect_sync, localization,
    message_arguments, security,
};
use effect::effect;
use effect::{
    AdmissionCapacity, Cancellation, Effect, Exit, HasClock, HasTaskSpawner, SharedValue,
};
use effect_server::{HasRequest, Request};
use effect_tokio::{TokioClock, TokioTasks};
use std::{
    num::{NonZeroU64, NonZeroUsize},
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};

/// Two workers are the existing `TokioTasks` adapter's minimum parallel provider.
const FIXTURE_WORKERS: usize = 2;
/// The availability case admits two independently scheduled probe workers.
const FIXTURE_PROBE_PARALLELISM: usize = 2;
/// Database, acknowledged and waiting are the three selected readiness signals.
const FIXTURE_READINESS_SIGNALS: usize = 3;
/// Each core timeout owns two race contenders. Reserve all three signal pairs,
/// the collection pair and the two workers, including contender release overlap.
const FIXTURE_TASK_CAPACITY: usize =
    2 * (FIXTURE_READINESS_SIGNALS + 1) + FIXTURE_PROBE_PARALLELISM;
/// Selected runtime/request services for finite Web checks; no hidden runtime.
struct Environment {
    /// The caller's monotonic service, shared by all fixture Effects.
    clock: TokioClock,
    /// Managed tasks include timeout contenders as well as bounded probe workers.
    tasks: TokioTasks,
    /// One native request/body owner used by output-cache checks.
    request: Request,
}
impl HasClock for Environment {
    /// Existing native clock selected through the fixture's sole R.
    type Clock = TokioClock;
    /// Borrow the retained service rather than creating a new time origin.
    fn clock(&self) -> &Self::Clock {
        &self.clock
    }
}
impl HasTaskSpawner for Environment {
    /// Existing native task provider, independent of the probe concurrency bound.
    type Tasks = TokioTasks;
    /// Borrow the caller-owned executor used by managed children.
    fn task_spawner(&self) -> &Self::Tasks {
        &self.tasks
    }
}
impl HasRequest for Environment {
    /// Keep the same metadata/body owner through each finite check.
    fn request(&self) -> &Request {
        &self.request
    }
}
/// Keep the caller-built reactor alive until all scope and provider cleanup settles.
fn environment()
-> Result<(Arc<tokio::runtime::Runtime>, Arc<Environment>), Box<dyn std::error::Error>> {
    let runtime = Arc::new(
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(FIXTURE_WORKERS)
            .enable_all()
            .build()?,
    );
    // Native task admission includes timeout contenders, not only Tokio threads.
    let tasks = TokioTasks::new(
        runtime.clone(),
        AdmissionCapacity::Bounded(positive(FIXTURE_TASK_CAPACITY)?),
    )
    .map_err(|defect| std::io::Error::other(defect.message().to_owned()))?;
    let request = Request::from_native(
        http::Request::new(axum::body::Body::empty()),
        Cancellation::try_new()?,
    );
    Ok((
        runtime.clone(),
        Arc::new(Environment {
            clock: TokioClock::new(runtime),
            tasks,
            request: request?,
        }),
    ))
}
struct TestExecution<E: Send + 'static> {
    /// Prepared recipe construction authority for contract fixtures.
    storage: effect::EffectConstruction<Environment, E>,
    /// Prepared fixture scope and cleanup execution authority.
    execution: effect::PreparedScopedExecution<E>,
    /// Finite run and result backing retained by fixture invocations.
    frames: effect::memory::RunFrames,
}

impl<E: Send + 'static> TestExecution<E> {
    fn new(
        on_capacity: fn(effect::memory::MemoryError) -> E,
    ) -> Result<Self, effect::memory::MemoryError> {
        use effect::memory::{Bytes, MemoryPlan, Partition, RegionId, RunFrames};
        let region = RegionId::named("web-contract-execution");
        let capacity = Bytes::new(16 * 1024 * 1024);
        let memory = MemoryPlan::new(
            capacity,
            &[Partition {
                id: region,
                capacity,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let layout = std::alloc::Layout::from_size_align(16384, 64)
            .map_err(|_| effect::memory::MemoryError::InvalidLayout)?;
        let recipes = memory.frames(region, 64, layout)?;
        let frames = RunFrames::new(
            memory.frames(region, 256, layout)?,
            memory.frames(region, 128, layout)?,
        )?
        .with_cancellation(&memory, region, 32, 32)?
        .with_child_cancellation_groups(
            &memory,
            region,
            32,
            32,
            NonZeroUsize::MIN.saturating_add(15),
            NonZeroUsize::MIN.saturating_add(7),
        )?;
        let cleanup = effect::PreparedCleanupConfig::new(
            effect::PreparedCleanupPool::<E>::prepare(&memory, region, 32, 16)?,
            memory.frames(region, 32, effect::PreparedCleanupPool::<E>::frame_layout())?,
        );
        let panics = effect::PreparedPanicPool::prepare(
            &memory,
            region,
            effect::PreparedPanicConfig {
                slots: 16,
                bytes_per_message: Bytes::new(256),
                overflow: effect::PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        let scopes = effect_scope! {
            prepare_pool; memory: &memory, metadata: region, scopes: 4,
            limits: effect::PreparedScopeLimits { finalizers: 8, segments: 2 },
            callbacks: memory.frames(region, 32, layout)?, cleanup: cleanup, panic_diagnostics: panics,
        }?;
        let execution = effect_scope! { prepare_execution; scopes: &scopes, frames: &frames, }?;
        let storage = effect! { construction; pool: &recipes, on_capacity: on_capacity, }?;
        let _sealed = memory.seal();
        Ok(Self {
            storage,
            execution,
            frames,
        })
    }
}

/// Literal positive bounds are scenario inputs; no unwrap/expect is needed.
fn positive(value: usize) -> Result<NonZeroUsize, Box<dyn std::error::Error>> {
    NonZeroUsize::new(value).ok_or_else(|| "positive fixture bound".into())
}

/// CSP's nonce is shared with rendering; none remains exclusive, and outer wrapping
/// preserves repeated fields on a finite short-circuit header owner.
#[test]
fn csp_nonce_and_outer_headers() -> Result<(), Box<dyn std::error::Error>> {
    let nonce = ResponseNonce::new("Y2FmZS1yZXNwb25zZQ==")?;
    let csp = csp! { directive(CspDirective::ScriptSrc, CspSources::nonce()); directive(CspDirective::ObjectSrc, CspSources::none()); }?;
    assert!(csp.header(Some(&nonce))?.to_str()?.contains(nonce.as_str()));
    assert!(csp.header(None).is_err());
    assert!(CspSources::new(vec![CspSource::None, CspSource::SelfOrigin]).is_err());
    let fixed_nonce = nonce.clone();
    let mut selected: Security<WebError, ()> = security! {
        csp: csp,
        nonce: move || {
            let nonce = fixed_nonce.clone();
            effect_sync! { once; body: move || nonce, }
        },
    }?;
    selected
        .headers
        .append("x-cafe", http::HeaderValue::from_static("first"));
    selected
        .headers
        .append("x-cafe", http::HeaderValue::from_static("second"));
    let mut headers = http::HeaderMap::new();
    selected.wrap_headers(&mut headers, Some(&nonce), false)?;
    assert_eq!(headers.get_all("x-cafe").iter().count(), 2);
    assert!(headers.contains_key("content-security-policy"));
    Ok(())
}

/// Forged left-prefix forwarding cannot override the first untrusted client; an
/// untrusted native socket ignores forwarding entirely.
#[test]
fn trusted_forwarding_suffix() -> Result<(), Box<dyn std::error::Error>> {
    let proxy = "127.0.0.1".parse()?;
    let policy = TrustedForwarding::new(vec![proxy], positive(3)?, ForwardedHeader::Standard)?;
    let mut headers = http::HeaderMap::new();
    headers.insert(
        "forwarded",
        http::HeaderValue::from_static(
            "for=192.0.2.9, for=198.51.100.4;proto=https;host=cafe.example",
        ),
    );
    let result = policy.resolve("127.0.0.1:8080".parse()?, &headers)?;
    assert_eq!(result.client.to_string(), "198.51.100.4");
    assert_eq!(result.scheme, Some(http::uri::Scheme::HTTPS));
    let ignored = policy.resolve("203.0.113.7:8080".parse()?, &headers)?;
    assert_eq!(ignored.client.to_string(), "203.0.113.7");
    assert!(ignored.scheme.is_none());
    Ok(())
}
/// Local read-only policy admits reads but rejects writes, while session admission
/// remains held until the actual owning scope joins its finalizer.
#[test]
fn local_admission_and_scope_permit() -> Result<(), Box<dyn std::error::Error>> {
    let control = Maintenance::new(
        MaintenanceMode::ReadOnly,
        RetryAfter::seconds(NonZeroU64::MIN),
    );
    assert!(control.decision(AdmissionClass::Read).is_ok());
    assert!(control.decision(AdmissionClass::Mutation).is_err());
    let (runtime, env) = environment()?;
    let admission = SessionAdmission::new(NonZeroUsize::MIN);
    let selected = admission.try_clone()?;
    let funding = TestExecution::new(WebError::Memory)?;
    let acquire_storage = funding.storage.try_clone()?;
    let owned = effect_scope! {
        storage: &funding.storage, execution: &funding.execution,
        body: move |scope| {
            let owner = match selected.try_clone() {
                Ok(owner) => owner,
                Err(error) => return Effect::construction_refused(&acquire_storage, error),
            };
            effect_map! {
                storage: &acquire_storage,
                program: selected.acquire(&acquire_storage, scope, |_| WebError::Rejected("capacity")),
                map: move |()| assert_eq!(owner.active(), 1),
            }
        },
    };
    let outcome = runtime.block_on(owned.run_with_frames(env.clone(), funding.frames));
    assert!(matches!(outcome, Exit::Success(())), "{outcome:?}");
    assert_eq!(admission.active(), 0);
    runtime.block_on(env.tasks.stop()?.wait())?;
    Ok(())
}
/// One typed catalogue identity and argument contract, with no generic stringifier.
struct Messages;
/// Greeting contract belongs only to the fixture catalogue family.
struct Greeting;
impl MessageContract for Greeting {
    /// Prevent cross-catalogue lookup.
    type Catalogue = Messages;
    /// Move one named customer value into a bound message.
    type Arguments = NamedArgument<String, ()>;
    /// Stable family identity used by resource validation.
    const CATALOGUE: &'static str = "cafe";
    /// Flattened resource key for the pickup greeting.
    const KEY: &'static str = "ready";
    /// Exact argument order accepted by the template.
    const FIELDS: &'static [&'static str] = &["customer"];
}
/// Prepare regional runtime, scopes, and localization storage for catalog reload tests.
#[allow(clippy::type_complexity)]
fn prepare_localization_fixture() -> Result<
    (
        effect::memory::Memory<'static>,
        effect::memory::RunFrames,
        effect::PreparedScopedExecution<LocalizationError>,
        crate::localization::LocalizationRuntimeMemory<Messages>,
        effect::EffectConstruction<Environment, LocalizationError>,
    ),
    Box<dyn std::error::Error>,
> {
    const REGION: effect::memory::RegionId = effect::memory::RegionId(182);
    let bytes = effect::memory::Bytes::new(32 * 1024 * 1024);
    let memory = effect::memory::MemoryPlan::new(
        bytes,
        &[effect::memory::Partition {
            id: REGION,
            capacity: bytes,
        }],
    )?
    .metadata(REGION)?
    .alignment(64)?
    .prepare()?;
    let layout = std::alloc::Layout::from_size_align(32768, 64)?;
    let recipes = memory.frames(REGION, 96, layout)?;
    let work = memory.frames(REGION, 256, layout)?;
    let cleanup_work = memory.frames(REGION, 64, layout)?;
    let frames = effect::memory::RunFrames::new(work.try_clone()?, cleanup_work)?
        .with_cancellation(&memory, REGION, 8, 8)?;
    let cleanup = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::<LocalizationError>::prepare(&memory, REGION, 16, 8)?,
        memory.frames(
            REGION,
            16,
            effect::PreparedCleanupPool::<LocalizationError>::frame_layout(),
        )?,
    );
    let scopes = effect_scope! {prepare_pool;memory:&memory,metadata:REGION,scopes:3,
    limits:effect::PreparedScopeLimits{finalizers:1,segments:0},callbacks:memory.frames(REGION,16,layout)?,cleanup:cleanup,}?;
    let execution = effect_scope! {prepare_execution;scopes:&scopes,frames:&frames,}?;
    let gates =
        effect::SemaphoreMemory::prepare(&memory, REGION, NonZeroUsize::MIN, 4, 1, &recipes)?;
    let services = crate::localization::LocalizationRuntimeMemory::<Messages>::prepare(
        &memory, REGION, 1, 4, &gates, &recipes, &execution,
    )?;
    let startup = effect! {construction;pool:&recipes,on_capacity:LocalizationError::Memory,}?;
    Ok((memory.seal(), frames, execution, services, startup))
}

/// Valid reload updates a new generation; malformed replacement preserves the
/// previous generation and an already pinned request keeps its original text.
#[test]
fn catalog_reload_failure_and_request_pin() -> Result<(), Box<dyn std::error::Error>> {
    let (runtime, env) = environment()?;
    let (_memory, frames, execution, services, startup) = prepare_localization_fixture()?;
    let version = Arc::new(AtomicUsize::new(0));
    let source = version.clone();
    let culture = CultureId::new("en-CA")?;
    let selected = culture.clone();
    let limits = CatalogLimits {
        bytes: positive(512)?,
        depth: positive(4)?,
        keys: positive(8)?,
        key_bytes: positive(64)?,
        value_bytes: positive(128)?,
        message_bytes: positive(128)?,
    };
    let resource = CatalogResource {
        identity: Arc::from("menu"),
        culture: culture.clone(),
        load: Arc::new(move || {
            let source = source.clone();
            effect_sync! {
                body: move || {
                bytes::Bytes::from_static(match source.load(Ordering::Acquire) {
                    0 => br#"{"ready":"Ready for {customer}"}"#,
                    1 => br#"{"ready":"Updated for {customer}"}"#,
                    _ => br#"{"ready":"{unknown}"}"#,
                })
            }, }
        }),
    };
    let definition = CatalogDefinition::<Messages, Environment>::new(
        "cafe",
        limits,
        vec![resource],
        vec![Contract::of::<Greeting>()],
    )?;
    let cultures = CultureSet::new(vec![culture.clone()], Vec::new(), culture)?;
    let localization = localization! {
        catalogue: definition,
        cultures: cultures,
        select_by: move |_| {
            let selected = selected.clone();
            effect_sync! {
                body: move || CatalogSelection {
                ui: selected.clone(),
                formatting: selected.clone(),
                vary: Arc::from([]),
            }, }
        },
        missing: MissingMessage::Fail,
    }?;
    let request = env.request.try_clone()?;
    let outer = startup.try_clone()?;
    let program = effect_scope! {
    storage: &outer, execution: &execution,
    body: move |scope| {
            let version = version.clone();
            let request = request.try_clone();
            effect! {
     bind;
     program: localization.scoped(scope, |error| error, &services, &startup),
     body: move |catalog| {
                let version = version.clone(); let request = request.as_ref().map_err(|error| *error).and_then(Request::try_clone);
                effect_future! {
                    exit_with_context; body: move |environment: Arc<Environment>, context| {
                    let catalog = catalog.try_clone().map_err(LocalizationError::Memory); let version = version.clone(); let request = request.as_ref().map_err(|error| *error).and_then(Request::try_clone).map_err(LocalizationError::Memory);
                    async move {
                        let catalog=match catalog{Ok(catalog)=>catalog,Err(error)=>return Exit::Fail(error)};
                        let request=match request{Ok(request)=>request,Err(error)=>return Exit::Fail(error)};
                        let first_request=match request.try_clone(){Ok(request)=>request,Err(error)=>return Exit::Fail(LocalizationError::Memory(error))};
                        let Exit::Success(pinned) = context.run(catalog.for_request(first_request), environment.clone()).await else { return Exit::Fail(LocalizationError::Admission); };
                        let message = match message_arguments! { message: Message::<Greeting>::new(), field("customer", String::from("Maya")); } { Ok(message) => message, Err(error) => return Exit::Fail(error) };
                        assert_eq!(pinned.text(&message).as_deref(), Ok("Ready for Maya"));
                        version.store(1, Ordering::Release);
                        let reloaded = context.run(catalog.reload(), environment.clone()).await;
                        assert!(matches!(reloaded, Exit::Success(())), "{reloaded:?}");
                        version.store(2, Ordering::Release);
                        assert!(matches!(context.run(catalog.reload(), environment.clone()).await, Exit::Fail(_)));
                        let Exit::Success(status) = context.run(catalog.status(), environment.clone()).await else { return Exit::Fail(LocalizationError::Admission); };
                        assert_eq!(status.generation, 1); assert!(status.failure.is_some());
                        assert_eq!(pinned.text(&message).as_deref(), Ok("Ready for Maya"));
                        let Exit::Success(current) = context.run(catalog.for_request(request), environment).await else { return Exit::Fail(LocalizationError::Admission); };
                        assert_eq!(current.text(&message).as_deref(), Ok("Updated for Maya")); Exit::Success(())
                    }
                }, }
            },
     }
        },
    };
    assert!(matches!(
        runtime.block_on(program.run_with_frames(env.clone(), frames.try_clone()?)),
        Exit::Success(())
    ));
    runtime.block_on(env.tasks.stop()?.wait())?;
    Ok(())
}
/// A cached finite response still executes its authorization/precondition gate on
/// every access. Explicit partition variation belongs to the same bounded key.
#[test]
fn finite_output_gate_before_retained_hit() -> Result<(), Box<dyn std::error::Error>> {
    let (runtime, env) = environment()?;
    let gates = Arc::new(AtomicUsize::new(0));
    let renders = Arc::new(AtomicUsize::new(0));
    let audience = Arc::new(AtomicUsize::new(0));
    let policy = FiniteOutputPolicy {
        name: Arc::from("public-menu"),
        response_bytes: positive(256)?,
        key_bytes: positive(256)?,
        entries: positive(2)?,
        maximum_active: NonZeroUsize::MIN,
        retain: Duration::from_secs(1),
        vary_headers: Arc::from([]),
        vary_query: false,
    };
    env.request.insert_extension(RootOutputCache {
        definition: OutputCacheDefinition::new(vec![policy.clone()])?,
    });
    let counted = renders.clone();
    let source = FiniteSource::text(http::HeaderMap::new(), move |_| {
        let counted = counted.clone();
        {
            let __dsl_program: Effect<String, WebError, Environment> = effect_sync! {
                body: move || {
                counted.fetch_add(1, Ordering::AcqRel);
                String::from("Espresso")
            }, };
            __dsl_program
        }
    })?;
    let counted = gates.clone();
    let funding = TestExecution::new(|error| SharedValue::new(WebError::Memory(error)))?;
    let program = effect_scope! {
    storage: &funding.storage, execution: &funding.execution,
    body: move |scope| {
            let counted = counted.clone();
            let partition = audience.clone();
            let next_audience = audience.clone();
            effect! {
     bind;
     program: OutputCache::scoped(
                scope,
                policy.clone(),
                source.clone(),
                move |_| {
                    let counted = counted.clone();
                    effect_sync! {
                        body: move || {
                        counted.fetch_add(1, Ordering::AcqRel);
                    }, }
                },
                |_| false,
                move |_, _| {
                    Ok(OutputPartition {
                        namespace: Arc::from("cafe"),
                        dimensions: vec![
                            Arc::from(partition.load(Ordering::Acquire).to_string()),
                            Arc::from("en-ca"),
                            Arc::from("text"),
                        ]
                        .into(),
                    })
                },
                |error| error,
            ),
     body: move |cache| {
                let second_cache = Arc::new(cache);
                let next_audience = next_audience.clone();
                let first_reply = second_cache.reply();
                effect! {
     bind;
     program: first_reply,
     body: move |_| {
                    let third_cache = Arc::clone(&second_cache);
                    let next_audience = next_audience.clone();
                    effect! {
     bind;
     program: second_cache.reply(),
     body: move |_| {
                        next_audience.store(1, Ordering::Release);
                        effect_map! { program: third_cache.reply(), map: |_| (), }
                    },
     }
                },
     }
            },
     }
        },
    };
    let outcome: Exit<(), SharedValue<WebError>> =
        runtime.block_on(program.run_with_frames(env.clone(), funding.frames));
    assert!(matches!(outcome, Exit::Success(())));
    assert_eq!(gates.load(Ordering::Acquire), 3);
    assert_eq!(renders.load(Ordering::Acquire), 2);
    runtime.block_on(env.tasks.stop()?.wait())?;
    Ok(())
}
/// Required readiness failure rejects traffic; optional health failure degrades;
/// liveness remains separately classified and completed signals survive timeout.
#[test]
fn distinct_availability_and_deadline_results() -> Result<(), Box<dyn std::error::Error>> {
    use crate::availability::{AvailabilityScopes, CollectionFailure, ProbeFailure};
    let (runtime, env) = environment()?;
    let parallelism = positive(FIXTURE_PROBE_PARALLELISM)?;
    let top = TestExecution::new(AvailabilityError::Memory)?;
    let collection = TestExecution::new(CollectionFailure::Memory)?;
    let probe = TestExecution::new(ProbeFailure::Memory)?;
    let frames = collection.frames.try_clone()?;
    let scopes = AvailabilityScopes {
        storage: top.storage,
        collection_storage: collection.storage,
        collection_execution: collection.execution,
        probe_storage: probe.storage,
        probe_execution: probe.execution,
    };
    let availability = availability! {
        scopes: scopes,
        service: "cafe",
        errors: |error| error,
        readiness("database", effect_sync! { body { false }, });
        optional_health("optional-report", effect_sync! { body { false }, });
        liveness("loop", effect_sync! { body { true }, });
        optional_readiness("acknowledged", effect_sync! { body { true }, });
        optional_readiness(
            "waiting",
            // Native futures retain ownership until cooperative cancellation
            // settles; the timeout then joins this loser before reporting expiry.
            effect_future! {
                with_env; body: |_: Arc<Environment>, cancellation| async move {
                let _ = cancellation.cancelled().await;
                false
            }, },
        );
        deadline: ProbeDeadlines {
            per_probe: Duration::from_millis(50),
            overall: Duration::from_secs(1),
        },
        parallelism: parallelism,
    }?;
    let ready: Exit<_, AvailabilityError> = runtime.block_on(
        availability
            .collect(ProbeRole::Readiness)
            .run_with_frames(env.clone(), frames.try_clone()?),
    );
    let Exit::Success(ready) = ready else {
        return Err(match ready {
            Exit::Die(defect) => defect.message().to_owned(),
            Exit::Success(_) | Exit::Fail(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
                String::from("readiness did not settle")
            }
        }
        .into());
    };
    assert!(!ready.accepting_traffic);
    assert!(
        ready
            .signals
            .iter()
            .any(|signal| signal.name.as_ref() == "acknowledged"
                && signal.state == SignalState::Available)
    );
    assert!(
        ready.signals.iter().any(
            |signal| signal.name.as_ref() == "waiting" && signal.state == SignalState::TimedOut
        )
    );
    let Exit::Success(health) = runtime.block_on(
        availability
            .collect(ProbeRole::Health)
            .run_with_frames(env.clone(), frames.try_clone()?),
    ) else {
        return Err("health did not settle".into());
    };
    assert!(health.accepting_traffic && health.degraded);
    let Exit::Success(live) = runtime.block_on(
        availability
            .collect(ProbeRole::Liveness)
            .run_with_frames(env.clone(), frames.try_clone()?),
    ) else {
        return Err("liveness did not settle".into());
    };
    assert!(live.accepting_traffic && !live.degraded);
    runtime.block_on(env.tasks.stop()?.wait())?;
    Ok(())
}
