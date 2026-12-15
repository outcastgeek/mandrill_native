//! ## Generate the API documentation
//!
//! From the workspace root, run:
//!
//! ```sh
//! cargo doc -p effect -p effect-macros -p effect-native-runtime -p effect-rayon -p effect-tokio -p effect-tracing -p effect-app --no-deps
//! ```
//!
//! Open `target/doc/effect/index.html` in a browser. The same directory
//! contains the companion crate indexes. Add `--document-private-items` to
//! include internal types and helpers. Generating documentation does not run
//! tests or start a runtime.
//!
//! ## Read the API in this order
//!
//! 1. [`Effect`], [`Exit`], and [`Defect`] explain a lazy description, one
//!    execution's terminal outcome, and the distinction between an expected
//!    `E` error and a defect.
//! 2. [`effect!`], [`ResourceBinding`], [`Scope`], and [`Fiber`] explain Rust
//!    binding syntax, resource lifetime, child ownership, cancellation, and
//!    joining. The macro expands at compile time; the work runs later.
//! 3. Capability traits such as [`HasTaskSpawner`], [`HasCpuExecutor`], and
//!    [`HasClock`] show how one environment `R` supplies all runtime and
//!    application dependencies. Tokio tasks and Rayon CPU work may coexist
//!    in the same `R`; no provider is selected by the core.
//! 4. Supply [`EffectConstruction`] to recipe forms that take construction
//!    storage. Use [`memory::RunFrames`] with [`Effect::run_with_frames`] for
//!    an interpreted run backed by caller-selected frames. The examples in
//!    `crates/effect/examples` show scoped receipt output (`bounded_receipt`),
//!    prepared queue and broadcast operations (`prepared_cafe_queue`), and a
//!    generated native run with retained output (`prepared_native_receipt`).
//!    The latter two build their programs with [`effect_prepare!`].
//! 5. Feature modules explain their own authorities and guarantees:
//!    [`Codec`], [`persistence`], [`rpc`], [`reactivity`], [`mod@cluster`],
//!    [`mod@workflow`], [`eventlog`], and [`transactional`].
//!
//! `Effect<A, E, R>` is a reusable recipe: `A` is its success value, `E` its
//! expected application error, and `R` the environment shared with a run.
//! Calling [`Effect::run`] creates a future; polling it executes the recipe.
//! A `Fail(E)` can be handled by expected-error recovery, while defects,
//! interruption, and cleanup failures retain distinct exit channels.
//! A method's `R: Has...` bound identifies the capability it requires.
//! `Arc<R>` shares services without cloning application payloads. `Fn`
//! callbacks stored in a recipe can run again; `FnOnce` callbacks belong to
//! one run. Generic capability calls normally use static dispatch; stored
//! `dyn` callbacks use a local Rust vtable, which is never persisted.
//!
//! Rustdoc's `[src]` link on each item opens its implementation. Read a
//! feature module's contract before reading its individual types: for
//! example, an invalidation is not evidence of a durable write, and a memory
//! engine cannot promise recovery after process loss.

#![doc = include_str!("../README.md")]

extern crate self as effect;

pub use effect_macros::{EffectEnvironment, EffectErrorLabel, EffectJsonSchema};
pub use effect_macros::{effect_drop_guard, memory, memory_lease, memory_vec, memory_write};

pub use effect_macros::{
    activity, activity_definition, atom, cache, cluster, cluster_schedule, dependency_cache,
    durable_queue, entity, entity_resource, event, event_group, handled_event, hydration,
    persisted_queue, projection, reactive_bridge, reactive_derived, reactive_query,
    reactive_source, rpc_middleware, rpc_operation, rpc_protocol, rpc_stream_middleware,
    rpc_stream_operation, rpc_stream_protocol, service, singleton, span, stream, transaction,
    workflow, workflow_definition,
};

pub use effect_macros::{
    codec, effect_all, effect_all_concurrent, effect_blocking, effect_cpu, effect_die, effect_fail,
    effect_finalizer, effect_for_each, effect_for_each_concurrent, effect_from_option,
    effect_from_result, effect_future, effect_map, effect_map_error, effect_on_interrupt,
    effect_permit, effect_prepare, effect_provide_some, effect_provided, effect_race,
    effect_recover, effect_ref, effect_repeat, effect_resource, effect_retry, effect_sandbox,
    effect_schema_parse, effect_scope, effect_scope_acquire, effect_socket, effect_stream_for_each,
    effect_sync, effect_timeout, effect_try_blocking, effect_try_cpu, effect_try_future,
    effect_try_sync, effect_uninterruptible, effect_using, effect_with_layer, layer, pool,
    request_resolver, schedule, sink, weak_cache,
};

/// Provider admission reservations and capacity accounting.
mod admission;
pub use admission::PreparedProviderAdmission as ProviderAdmissionReservation;
/// Scoped caching with explicit refresh and shutdown ownership.
mod cache;
/// Cancellation state, waiters, and prepared cancellation trees.
mod cancellation;
/// Secondary cleanup diagnostics and prepared accumulation storage.
mod cleanup_failures;
/// Monotonic clock capabilities and controllable test clocks.
mod clock;
/// Cluster addressing, ownership, and distributed entity coordination.
pub mod cluster;
/// Typed configuration lookup, parsing, and source capabilities.
mod config;
/// Console output capabilities and bounded prepared output.
mod console;
/// Calendar-aware cron parsing, evaluation, and occurrence policies.
mod cron;
/// Infrastructure failures and bounded panic diagnostics.
mod defect;
/// Single-assignment effect outcomes shared between producers and waiters.
mod deferred;
/// Dependency-aware memoization and invalidation.
mod dependency_cache;
/// UTC instants, wall-clock capabilities, and deadline arithmetic.
mod duration;
/// Bounded framing, line-delimited JSON, and schema-directed binary codecs.
pub mod encoding;
/// Event journal contracts, replication, and event-log operations.
pub mod eventlog;
/// Task scheduling capabilities and cancellation requirements.
mod execution;
/// Terminal execution outcomes and cleanup failure composition.
mod exit;
/// Owned child execution, status inspection, cancellation, and joining.
mod fiber;
/// HTTP request, response, transport, and streaming contracts.
pub mod http;
/// Execution machinery and synchronization used by core recipes.
mod internal;
/// CPU and blocking work submission capabilities.
mod job;
/// One-way opening latches and their prepared waiters.
mod latch;
/// Environment construction and scoped service composition.
mod layer;
/// Explicit memory regions, reservations, buffers, and ownership cells.
///
pub mod memory;
/// Metric identities, recorder capabilities, and prepared series storage.
mod metric;
/// Ownership of native context storage for prepared execution.
mod native_context;
/// Owned run drivers and transfer of terminal outcomes.
mod owned_run;
/// Concurrent execution and prepared cohort coordination.
mod parallel;
pub use parallel::PreparedUnitCohorts;
/// Key-partitioned permit accounting and acquisition.
mod partitioned_semaphore;
/// Durable storage contracts, persisted execution, and recovery protocols.
pub mod persistence;
/// Scoped resource pooling, leases, and shutdown.
mod pool;
/// Fixed-capacity admission resources for prepared execution.
mod prepared_admission;
/// Region-backed atomic references for prepared state.
mod prepared_atomic_ref;
/// Prepared single-assignment outcome cells and waiters.
mod prepared_deferred;
/// Prepared ownership for callbacks transforming terminal outcomes.
mod prepared_exit_mapper;
/// Prepared gate cells and capacity accounting.
mod prepared_gate;
/// Prepared one-shot channels retaining physical outcome ownership.
mod prepared_oneshot;
/// Fixed-capacity partitioned permit storage.
mod prepared_partitioned_semaphore;
/// Prepared payload cells, reservations, links, and published views.
mod prepared_payload;
/// Startup-prepared execution providers and result ownership.
pub mod prepared_provider;
/// Prepared broadcast channels and subscription storage.
mod prepared_pub_sub;
/// Prepared queue cells and bounded message ownership.
mod prepared_queue;
/// Prepared permit pools and acquisition state.
mod prepared_semaphore;
/// Prepared observable references and subscriber storage.
mod prepared_subscription_ref;
/// Prepared state protected by asynchronous ownership.
mod prepared_synchronized_ref;
/// Prepared watch cells for observing changing state.
mod prepared_watch;
/// Stable primary-key encoding for domain identities.
mod primary_key;
/// Lazy effect recipes and their compositional operations.
#[path = "effect.rs"]
mod program;
/// Broadcast message delivery and subscription lifecycle.
mod pub_sub;
/// Asynchronous queue operations and shutdown semantics.
mod queue;
/// Randomness capabilities and deterministic test sources.
mod random;
/// Reactive sources, derived values, bridges, and invalidation.
pub mod reactivity;
/// Mutable references exposed through effect operations.
mod reference;
/// Typed request descriptions and request identity.
mod request;
/// Request batching, resolution, and resolver ownership.
mod request_resolver;
/// Scoped resource acquisition, use, and release.
mod resource;
/// Typed RPC protocols, middleware, transports, and streaming.
pub mod rpc;
/// Repeat and retry scheduling with explicit timing policies.
mod schedule;
/// Schema descriptions, validation, and typed codecs.
mod schema;
/// Resource scopes, finalizer registration, and close ownership.
mod scope;
/// Permit-based admission and scoped acquisition.
mod semaphore;
/// Stream consumption and terminal accumulation.
mod sink;
/// Lazy stream production, composition, and backpressure.
mod stream;
/// Observable reference updates and change subscriptions.
mod subscription_ref;
/// Asynchronously synchronized state updates.
mod synchronized_ref;
/// Trace and span capabilities for effect execution.
mod telemetry;
/// Transactional references, collections, and journaled updates.
pub mod transactional;
/// Weakly retained cached values and load coordination.
mod weak_cache;
/// WebSocket frame, transport, and connection contracts.
pub mod websocket;
/// Workflow definitions, durable execution, and activity coordination.
pub mod workflow;

pub use cancellation::{
    Cancellation, OwnedCancellationWait, PreparedCancellationBank, PreparedCancellationPool,
    PreparedCancellationTree,
};
pub use cleanup_failures::{
    CleanupFailures, CleanupFailuresIntoIter, CleanupReturnWaiter, PreparedCleanupAccumulator,
    PreparedCleanupConfig, PreparedCleanupPool,
};
pub use clock::{
    Clock, ClockError, ClockFuture, ClockTick, HasClock, PreparedClockAdvance,
    PreparedClockCapacity, PreparedClockError, PreparedClockTick, PreparedClockWait,
    PreparedTestClock, TestClock, TestClockAdvance,
};
/// Prepared configuration lookup and bounded source storage.
mod prepared_config;
/// Prepared effect configuration resources and capacities.
mod prepared_effect_config;
pub use config::{
    Config, ConfigError, ConfigErrorKind, ConfigPath, ConfigPathError, ConfigSource, EffectConfig,
    HasConfigSource, MemoryConfigSource,
};
pub use console::{
    Console, ConsoleChannel, HasConsole, PreparedConsole, PreparedConsoleError, StandardConsole,
};
pub use cron::{
    CalendarOccurrence, CalendarTimeError, CalendarTransitionPolicy, CalendarZone, CivilDateTime,
    Cron, CronBudgetKind, CronEvalError, CronEvalErrorKind, CronFieldKind, CronParseError,
    CronParseErrorKind, CronSearchBudget, DayMatch, FixedOffsetZone, GapPolicy, LocalResolution,
    MissedOccurrencePolicy, OccurrencePhase, OverlapPolicy, PreparedCronError,
};
pub use defect::{
    Defect, DefectKind, LibraryDefect, PanicMessageOverflow, PreparedPanicConfig,
    PreparedPanicDemand, PreparedPanicPool, PreparedPanicReservation, PreparedUtf8DiagnosticPool,
    PreparedUtf8DiagnosticReservation,
};
pub use deferred::Deferred;
pub use duration::{Deadline, HasWallClock, TestWallClock, TimeError, UtcMillis, WallClock};
pub use effect_macros::{effect, persistable, schema, schema_enum};
pub use execution::{HasCancellation, HasTaskSpawner, ScheduledTask, TaskSpawner};
pub use exit::{CleanupFailure, Exit, Finalization, PrimaryOutcome, PrimaryOutcomeRef};
pub use fiber::{Fiber, FiberStatus, OutcomeStatus, SharedExit};
pub use internal::runtime::prepared_graph::ResourceValue as PreparedGraphResourceValue;
pub use internal::runtime::prepared_graph::scope_binding::{
    ScopePermit as PreparedScopePermit, TargetMismatch as PreparedScopeTargetMismatch,
};
pub use internal::runtime::{
    ConstructionShape, ConstructionSite, ConstructionVacancy, DynamicRunContract, LeasedRunFuture,
    LeasedRunResult, PreparedCancellation, PreparedCancellationObservation,
    PreparedCancellationSignalWait, PreparedCancellationWait, PreparedConstructionPool,
    PreparedDriver, PreparedInvocation, PreparedNativeAdmission, PreparedNativeFuture,
    PreparedNativeReservation, PreparedOutput, PreparedOutputOwnerReservation,
    PreparedOutputOwnerView, PreparedOwnedDriver, PreparedPollHook, PreparedPollInstrumentation,
    PreparedRun, PreparedRunContext, PreparedRunDemand, PreparedRunPlan, ReservedOutputOrigins,
    construction_site, join_prepared_native,
};
pub use job::{BlockingExecutor, CpuExecutor, HasBlockingExecutor, HasCpuExecutor, ScheduledJob};
pub use latch::{Latch, PreparedLatch, PreparedLatchWait};
pub use layer::Layer;
pub use metric::{
    GaugeValue, HasMetricRecorder, MemoryMetricRecorder, MetricAggregate, MetricCapacity,
    MetricDescriptor, MetricDomain, MetricError, MetricKind, MetricLabels, MetricName,
    MetricRecorder, MetricSample, MetricSeries, MetricValue, PreparedMetricCapacity,
    PreparedMetricDraft, PreparedMetricError, PreparedMetricRecorder, PreparedMetricSeries,
    PreparedMetricSnapshot,
};
pub use native_context::{
    NativeContext, PollInstrumentation, PollScope, PreparedContextualFutureLayouts,
    PreparedContextualFutureReservation, PreparedScopedExecution,
};
pub use owned_run::{RunDriver, RunObserver};
pub use prepared_admission::{
    PreparedAdmissionError, PreparedAdmissionPermit, PreparedCapacityPermit, PreparedDriverPermit,
    PreparedProviderAdmission, PreparedProviderDrain,
};
pub use prepared_atomic_ref::PreparedAtomicRef;
pub use prepared_config::{
    HasPreparedConfigStore, PreparedConfig, PreparedConfigStore, PreparedMemoryConfigCapacity,
    PreparedMemoryConfigDemand, PreparedMemoryConfigSource,
};
pub use prepared_deferred::{
    PreparedDeferred, PreparedDeferredError, PreparedDeferredWait, PreparedExitBorrow,
    PreparedSharedExit,
};
pub use prepared_effect_config::{
    HasPreparedConfigSource, PreparedConfigFailure, PreparedConfigLoadError, PreparedConfigSource,
    PreparedConfigStoreSource, PreparedEffectConfig, PreparedEffectConfigWithDefault,
};
pub use prepared_exit_mapper::PreparedExitMapper;
pub use prepared_gate::PreparedGate;
pub use prepared_oneshot::{
    PreparedOneshotClosed, PreparedOneshotPool, PreparedReceiver, PreparedSender, prepared_oneshot,
    prepared_oneshot_storage_bytes,
};
pub use prepared_partitioned_semaphore::PreparedPartitionedSemaphore;
pub use prepared_payload::{
    PreparedPayloadLink, PreparedPayloadPool, PreparedPayloadReservation, PreparedPayloadView,
};
pub use prepared_pub_sub::{
    PreparedCallbackPubSub, PreparedCandidateFailure, PreparedPubSub, PreparedPubSubCapacity,
    PreparedPubSubDemand, PreparedPubSubError, PreparedPublication, PreparedPublish,
    PreparedSubscription, PreparedSubscriptionEvent, PreparedSubscriptionTake,
};
pub use prepared_queue::{
    PreparedQueue, PreparedQueueCapacity, PreparedQueueDemand, PreparedQueueItem,
    PreparedQueueOffer, PreparedQueueOfferReservation, PreparedQueueReceiver, PreparedQueueTake,
};
pub use prepared_semaphore::{
    PreparedSemaphore, PreparedSemaphoreAcquire, PreparedSemaphoreError, PreparedSemaphorePermit,
};
pub use prepared_subscription_ref::{
    PreparedSubscriptionRef, PreparedSubscriptionSet, PreparedSubscriptionSnapshot,
};
pub use prepared_synchronized_ref::{PreparedSynchronizedRef, PreparedSynchronizedRefDemand};
pub use prepared_watch::{
    PreparedWatchBorrow, PreparedWatchClosed, PreparedWatchPool, PreparedWatchPublication,
    PreparedWatchReceiver, PreparedWatchSender, PreparedWatchView, prepared_watch,
    prepared_watch_storage_bytes,
};
pub use program::{Effect, EffectConstruction};
pub use queue::{AsyncQueue, QueueCapacity, QueueError, QueueShutdown};
pub use random::{HasRandom, Random, RandomFn, UnitInterval};
pub use reference::AtomicRef;
pub use resource::{Release, ResourceAdmission, ResourceBinding, ResourceValue};
pub use schedule::{
    CombineSampling, Deterministic, GrowthFactor, NonnegativeFactor, PreparedSchedule,
    PreparedScheduleAttempt, PreparedScheduleTransition, Randomized, Schedule, ScheduleDecision,
    ScheduleSampling,
};
pub use schema::{
    AnyOfValue, ArrayConstraints, CheckedPattern, Codec, ConfiguredCodec, Decimal, DecimalError,
    DomainCodec, DuplicateFields, EffectSchema, IssueBudget, IssueSegment, JsonExactNumber,
    JsonRecordBacking, JsonRepresentation, JsonSchemaDocument, JsonValue, JsonWriter,
    JsonWriterPolicy, JsonWriterSink, LiteralEnumValue, MultiplePatternPolicy, NativeField,
    NativeFields, NativeNil, NativeRecordBuilder, NumericConstraint, ObjectConstraints,
    ObjectRepresentation, ParseContext, ParseLimits, ParsePolicy, PatternPolicy, PatternProperty,
    PrefixElement, PrefixValue, PreparedAnyOfValue, PreparedArrayOperationCapacity,
    PreparedArrayOperationPool, PreparedCodec, PreparedContextDefaultRecord, PreparedDefaultRecord,
    PreparedDiagnosticText, PreparedDiagnosticTextBuilder, PreparedDiagnosticTextError,
    PreparedEffectRecordAdded, PreparedEffectRecordBuilder, PreparedEffectRecordBuilt,
    PreparedEffectRecordCodec, PreparedEffectRecordField, PreparedEffectRecordFields,
    PreparedEffectRecordNil, PreparedEffectRecordResources, PreparedEffectRecordWithPolicy,
    PreparedGenericRecordBacking, PreparedGenericRecordResources, PreparedIssueAccumulator,
    PreparedIssueMemory, PreparedIssueMemoryCapacity, PreparedIssueMemoryDemand, PreparedJsonArray,
    PreparedJsonArrayBuilder, PreparedJsonArrayCapacity, PreparedJsonArrayCodec,
    PreparedJsonArrayCodecResources, PreparedJsonArrayDemand, PreparedJsonArrayPool,
    PreparedJsonDocument, PreparedJsonExactNumber, PreparedJsonKind, PreparedJsonMapCodec,
    PreparedJsonMapCodecResources, PreparedJsonObjectCursor, PreparedJsonObjectRepresentation,
    PreparedJsonObjectWriteAdmission, PreparedJsonOutput, PreparedJsonParserCapacity,
    PreparedJsonParserDemand, PreparedJsonParserPool, PreparedJsonReaderPool,
    PreparedJsonSequenceCursor, PreparedJsonSequenceRepresentation,
    PreparedJsonSequenceWriteAdmission, PreparedJsonString, PreparedJsonValidationCapacity,
    PreparedJsonValidationDemand, PreparedJsonValidationPool, PreparedJsonValue,
    PreparedJsonWriterCapacity, PreparedJsonWriterPool, PreparedJsonWriterSinkReservation,
    PreparedLiteralEnumValue, PreparedMapOperationCapacity, PreparedMapOperationPool,
    PreparedNumericScratchCapacity, PreparedNumericScratchDemand, PreparedNumericScratchPool,
    PreparedObjectAssembly, PreparedObjectCodec, PreparedObjectCodecResources,
    PreparedObjectConstraints, PreparedObjectCursor, PreparedObjectEntry,
    PreparedObjectOperationCapacity, PreparedObjectOperationPool, PreparedObjectRepresentation,
    PreparedObjectValue, PreparedOptionalRecord, PreparedParseContextCapacity,
    PreparedParseContextDemand, PreparedParseContextPool, PreparedPatternCacheDemand,
    PreparedPatternProperty, PreparedPrefixElement, PreparedPrefixValue, PreparedPureCodec,
    PreparedRecordBuilder, PreparedRecordChildDefaultValidator,
    PreparedRecordContextDefaultValidator, PreparedRecordDefaulted, PreparedRecordField,
    PreparedRecordFields, PreparedRecordIssues, PreparedRecordNil, PreparedRecordOperationCapacity,
    PreparedRecordOperationPool, PreparedRecordOptional, PreparedRecordRepresentation,
    PreparedRecordRequired, PreparedSchemaMemory, PreparedSchemaMemoryCapacity,
    PreparedSchemaMemoryDemand, PreparedSequenceCodec, PreparedSequenceCodecResources,
    PreparedSequenceCursor, PreparedSequenceOperationCapacity, PreparedSequenceOperationPool,
    PreparedSequenceRepresentation, PreparedTaggedEnumBuilder, PrimitiveShape, PureCodec,
    RecordBacking, RecordBuilder, RecordField, RecordFields, RecordNil, RepresentationError,
    RepresentationLimits, RepresentationPrecision, Schema, SchemaAst, SchemaErrorMode, SchemaIssue,
    SchemaIssueKind, SchemaPolicy, SchemaProperty, SchemaReference, SchemaResource, SchemaShape,
    SequenceRepresentation, SharedPreparedJsonArray, SharedPreparedJsonValue, StoredCleanup,
    StoredDefect, StoredFinalization, StoredOutcome, StoredPrimary, StringConstraints,
    StringLengthUnit, StringPattern, TaggedEnumBuilder, UnknownFields, UnknownLiteralPolicy,
    ValueKind, export_json_schema, json_all_of, json_any_of, json_array, json_array_constraints,
    json_bool, json_bytes, json_decimal, json_exact_number, json_f64, json_i64, json_literal,
    json_literal_enum, json_null, json_nullable, json_object_constraints, json_one_of, json_option,
    json_prefix_rest, json_prepared_all_of, json_prepared_any_of, json_prepared_array,
    json_prepared_array_constraints, json_prepared_bool, json_prepared_bytes,
    json_prepared_exact_number, json_prepared_f64, json_prepared_i64, json_prepared_literal,
    json_prepared_literal_enum, json_prepared_null, json_prepared_nullable,
    json_prepared_object_constraints, json_prepared_one_of, json_prepared_prefix_rest,
    json_prepared_string, json_prepared_string_constraints, json_prepared_tuple2,
    json_prepared_u64, json_result, json_stable_key, json_string, json_string_constraints,
    json_string_pattern, json_tuple2, json_u64, json_utc_millis, native_array, native_map,
    prepared_issue_at, prepared_unknown_field, prepared_view_kind, stored_outcome_codec,
    value_kind,
};
pub use scope::{
    AdmittedScopedAcquisition, PreparedCheckpoint, PreparedCleanupDemand, PreparedCloseWait,
    PreparedFutureResourceBinding, PreparedFutureResourcePlan, PreparedRelease,
    PreparedReleasePlan, PreparedResourceBinding, PreparedResourceDemand, PreparedResourcePlan,
    PreparedResourceValue, PreparedScope, PreparedScopeAdmissionError, PreparedScopeClose,
    PreparedScopeCloseDemand, PreparedScopeDemand, PreparedScopeLimits, PreparedScopeOwner,
    PreparedScopePool, Scope, ScopeCloseStatus,
};
pub use semaphore::{Semaphore, SemaphoreError, SemaphoreMemory, SemaphorePermit};
pub use sink::{PreparedFoldPool, PreparedFoldValue, Sink};

/// Safe construction bridge for procedural macro expansion.
#[doc(hidden)]
pub mod __private {
    pub use crate::defect::{CleanupUnwinds, retire_panic_payload};
    use crate::effect_sync;
    pub use crate::prepared_synchronized_ref::PreparedSynchronizedWrite;
    pub use crate::schema::{PreparedJsonField, PreparedJsonProjectionError, PreparedJsonShape};
    pub use effect_macros::{cms, derive_arc_capability, derive_cms_request_environment};

    pub use crate::Exit;
    pub use crate::internal::macro_future::{
        AsyncBindable, MacroContext, async_workflow_with_storage, reusable_scoped_in,
    };
    pub use crate::internal::runtime::prepared_graph;
    pub use crate::internal::runtime_storage::{ReservedOnce, ReservedOnceReservation};
    pub use crate::internal::scoped_body::ScopedBody;
    pub use crate::internal::workflow::{
        Bindable, StoredBindable, Workflow, bind, bind_in, defer, defer_in, once, reusable,
        reusable_in, success, success_in,
    };

    /// Preserve a synchronous environment projection's owned success or defect.
    pub fn service_exit<A, E, R>(
        project: impl Fn(&R) -> crate::Exit<A, E> + Send + Sync + 'static,
    ) -> crate::Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
    {
        crate::Effect::ready(move |env, _| project(env))
    }

    /// Adapt an extracted pure two-input recipe to a delayed sync-once Effect.
    /// Sharing applies only to the reusable callback; both invocation inputs move once.
    pub fn sync_callback2<A, B, C, E, R>(
        callback: impl Fn(A, B) -> C + Send + Sync + 'static,
    ) -> impl Fn(A, B) -> crate::Effect<C, E, R> + Send + Sync
    where
        A: Send + 'static,
        B: Send + 'static,
        C: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
    {
        let callback = std::sync::Arc::new(callback);
        move |a, b| {
            let callback = std::sync::Arc::clone(&callback);
            effect_sync! { once; body: move || callback(a, b), }
        }
    }

    /// Fix the borrowed-primary factory boundary before a macro stores its callback.
    /// Each invocation may inspect any outcome lifetime and returns owned cleanup.
    pub fn primary_release<T, E, R, C>(
        callback: impl for<'outcome> Fn(T, crate::PrimaryOutcomeRef<'outcome, E>) -> C
        + Send
        + Sync
        + 'static,
    ) -> impl for<'outcome> Fn(T, crate::PrimaryOutcomeRef<'outcome, E>) -> crate::Release<E, R>
    + Send
    + Sync
    where
        T: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        C: Into<crate::Release<E, R>>,
    {
        move |resource, primary| callback(resource, primary).into()
    }

    /// Transfer a scoped body's cleanup to its canonical owned cleanup Effect.
    ///
    /// The first owner drains the complete non-Clone cleanup outcome after ordered
    /// protected settlement. The enclosing `Scope::scoped` acknowledges this explicit
    /// transfer; the native body must preserve that outcome in its returned exit.
    /// Native adapters use this boundary to finish request resources before their
    /// surrounding trace or completion observer ends. Construction retains the
    /// existing abandonment guard and creates no new scope or execution engine.
    #[doc(hidden)]
    pub fn close_scope_owned<E, R>(
        scope: impl std::borrow::Borrow<crate::Scope<E>>,
    ) -> crate::Effect<(), E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
    {
        let scope: &crate::Scope<E> = std::borrow::Borrow::borrow(&scope);
        scope.close_scoped_owned()
    }
}

pub use stream::{
    Chunk, ChunkIntoIter, PreparedChunk, PreparedChunkIntoIter, PreparedChunkPool,
    PreparedChunkValues, PreparedStream, PreparedStreamPull, Stream, StreamBodyMemory,
    StreamBufferOptions, StreamContext, StreamReader,
};
pub use telemetry::{
    Annotations, DiagnosticCapacity, DiagnosticOverflow, Diagnostics, HasLogger, HasTracer,
    LogEvent, LogLevel, Logger, PreparedDiagnostic, PreparedDiagnosticCapacity,
    PreparedDiagnosticError, PreparedDiagnosticSnapshot, PreparedDiagnostics, PreparedLogEvent,
    PreparedTraceAnnotations, PreparedTraceCapacity, PreparedTraceContext, PreparedTracePool,
    SharedAnnotations, SpanFinish, SpanId, SpanOutcome, SpanStart, TraceContext, Tracer,
};

pub use admission::{
    AdmissionCapacity, AdmissionError, AdmissionPermit, AdmittedJob, AdmittedTask,
    ProviderAdmission, ProviderDrain,
};

pub use http::{
    FetchFailure, HasHttpTransport, HttpBody, HttpBodyBytes, HttpBodyMemory,
    HttpBodyMemoryCapacity, HttpBodyReadError, HttpBodyStorage, HttpBodyText, HttpHeaders,
    HttpHeadersBuilder, HttpHeadersCapacity, HttpHeadersIter, HttpHeadersMemory, HttpMethod,
    HttpRequest, HttpRequestBytes, HttpRequestMemory, HttpRequestMemoryCapacity, HttpRequestText,
    HttpResponse, HttpResponseMemory, HttpResponseMemoryCapacity, HttpResponseRejection,
    HttpResponseRejectionCause, HttpResponseStorage, HttpStatus, HttpTransport, HttpTransportError,
    OwnedHttpBody, PreparedTransportFuture, RequestOptions, TransportFuture,
};

pub use websocket::{
    HasWebSocketTransport, InvalidWebSocketMessage, OwnedWebSocket, WebSocket, WebSocketBytes,
    WebSocketCloseInfo, WebSocketConnectOptions, WebSocketConnection, WebSocketError,
    WebSocketFragmentKind, WebSocketFrame, WebSocketLimits, WebSocketMemory,
    WebSocketMemoryCapacity, WebSocketMessage, WebSocketMetadataCapacity, WebSocketMetadataMemory,
    WebSocketMetadataText, WebSocketOperation, WebSocketProtocol, WebSocketProtocolError,
    WebSocketProtocols, WebSocketReceive, WebSocketText, WebSocketTextStorage, WebSocketTransport,
    WebSocketTransportError,
};

pub use partitioned_semaphore::PartitionedSemaphore;
pub use pool::{
    Pool, PoolCapacity, PoolEndStatus, PoolLease, PreparedPoolSnapshots, PreparedPoolStorage,
};

pub use pub_sub::{
    CallbackContention, CallbackDrop, CallbackOverflow, CallbackPubSub, CallbackPubSubOptions,
    CallbackPublish, PubSub, PubSubError, PubSubMemoryCapacity, PubSubOptions, PubSubOverflow,
    PubSubPublicationCapacity, PubSubPublicationStorage, PubSubShutdown, PubSubShutdownCapacity,
    PubSubShutdownStorage, PubSubSubscriptionStorage, PubSubValue, PublishReport, ReplayPolicy,
    Subscription, SubscriptionEvent,
};
pub use subscription_ref::{
    OrdinarySubscriptionRef, SubscriptionRef, SubscriptionRefMemory, SubscriptionRefMemoryCapacity,
    SubscriptionSnapshot,
};
pub use synchronized_ref::{
    SynchronizedRef, SynchronizedRefError, SynchronizedRefMemory, SynchronizedRefReservation,
};

pub use primary_key::{
    KeyDomain, KeyError, KeyNamespace, KeyParts, KeySegment, KeySegmentRef, PreparedKeyError,
    PreparedKeyPool, PreparedStableKey, StableKey,
};
pub use request::{Request, RequestGroup, RequestKey};
pub use request_resolver::{
    HasRequestScope, PreparedRequestBatch, PreparedResolvedBatch, PreparedResolverCapacity,
    PreparedResolverIndex, RequestBatchInput, RequestResolver, RequestResolverError, RequestScope,
};

pub use cache::{
    Cache, CacheAdmission, CacheCapacity, CacheConfig, CacheKey, CacheLookup, CacheObservation,
    CacheOptions, CachePolicy, CacheTtl, PreparedCacheCapacity, PreparedCacheIndex,
    PreparedCacheRefusals, PreparedCacheStorage, SharedValue,
};
pub use cache::{PreparedSharedValuePool, PreparedSharedValueReservation};
pub use dependency_cache::{
    DependencyCache, DependencyCacheCoalescingPolicy, DependencyCacheError, DependencyCachePolicy,
    DependencyValue, PreparedDependencies, PreparedDependencyCache, PreparedDependencyCacheIndex,
    PreparedDependencyPayloadIndex, PreparedDependencyPolicy, PreparedDependencyPool,
    PreparedDependencyStorage, PreparedDependencyValue, PreparedDependencyWriter,
};

pub use weak_cache::{
    CachePartition, PreparedWeakCacheCapacity, PreparedWeakCacheStorage, WeakCache, WeakCacheValue,
};

/// Typed native-service operation and resource mapping over the application environment.
mod service;
#[doc(hidden)]
pub use service::{ServiceBindable, ServiceBody, ServiceContext, ServiceOperationFactory};
pub use service::{ServiceOperation, ServiceResource};
