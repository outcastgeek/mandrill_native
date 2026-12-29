//! Zig Effect: lazy typed work with environment-owned memory and I/O.
//! `Effect(A, E, R)` describes work producing `A`, failing with `E`, and
//! requiring caller-defined environment `R`. `R` supplies sealed regional
//! memory (`memory.Memory` / frame pools / run arenas) and a sealed I/O
//! topology (`io.IoTopology`) — zero ambient allocators or global executors.
//! `run`, `runAsync`, and `runFramed` enforce `requireEscapable` on root `A`
//! and `E` channels and expose all terminal outcomes through `Exit(A, E)`.
//!
//! ## Core namespaces
//! - `memory`: regional memory planning, `PreparingMemory` -> `Memory`,
//!   `SlotPool`, `FramePool(.work/.cleanup)`, `RunArenaPool`, `BufferPool`,
//!   `TextPool`, `FixedVector`, `NativeAllocationDomain`, `RegionalOwner`,
//!   and `Admission`.
//! - `io`: `IoDomainId`-tagged topology planning, `PreparingIo` ->
//!   `IoTopology`, `IoBridge`, `TaskHandle`, and lane dispatch (`onDomain`,
//!   `onCpu`, `onBlocking`, `onEvented`, `onControl`).
//!
//! ## Start with one effect
//! `A` is the success type, `E` is the expected application-error type, and
//! `R` is the caller's environment type. Constructing an effect describes work;
//! `run(&env, program)` executes it. Switch on `Exit(A, E)` variants
//! `.success`, `.fail`, `.interrupted`, `.die`, and `.finalization_failed`.
//!
//! ## Compose and execute
//! `EffectBuilder(E, R)` supplies comptime-checked sequencing, loops,
//! finalizers, and scoped resource binding. `runAsync` returns an `AsyncRun`
//! handle; `runFramed` binds a run to a `RunArenaPool` lease whose storage is
//! reset strictly after `Scope.drain` finishes. `Scope` and `ScopePool` own
//! resource finalizers and child lifetimes.
//!
//! ## Feature modules
//! `Schema`/`SchemaBuilder` define typed representations; `Persistable`/
//! `PersistedQueue`, `RpcSession`/`RpcProtocolBuilder`, `AtomBuilder`,
//! `ClusterEntityBuilder`, `WorkflowBuilder`, `EventBuilder`, and
//! `TransactionBuilder` compose higher-level capabilities over `Effect`.

/// Regional memory planning, sealed `Memory`, typed pools, frame arenas,
/// run arenas, fixed collections, native domains, and admission control.
pub const memory = @import("memory/memory.zig");

/// Domain-tagged I/O topology planning, sealed `IoTopology`, bridges, and
/// lane-checked task dispatch.
pub const io = struct {
    pub const IoDomainId = @import("io/types.zig").IoDomainId;
    pub const IoBackendKind = @import("io/types.zig").IoBackendKind;
    pub const IoCapabilities = @import("io/types.zig").IoCapabilities;
    pub const IoDomainSpec = @import("io/types.zig").IoDomainSpec;
    pub const IoError = @import("io/types.zig").IoError;
    pub const TaskJob = @import("io/types.zig").TaskJob;

    pub const IoPlanSpec = @import("io/configuration.zig").IoPlanSpec;
    pub const comptimeIoPlan = @import("io/configuration.zig").comptimeIoPlan;
    pub const plan = @import("io/configuration.zig").comptimeIoPlan;

    pub const CustomIoBinding = @import("io/topology.zig").CustomIoBinding;
    pub const TaskHandle = @import("io/topology.zig").TaskHandle;
    pub const PreparingIo = @import("io/topology.zig").PreparingIo;
    pub const IoTopology = @import("io/topology.zig").IoTopology;

    pub const IoBridge = @import("io/bridge.zig").IoBridge;

    pub const onDomain = @import("io/dispatch.zig").onDomain;
    pub const onCpu = @import("io/dispatch.zig").onCpu;
    pub const onBlocking = @import("io/dispatch.zig").onBlocking;
    pub const onEvented = @import("io/dispatch.zig").onEvented;
    pub const onControl = @import("io/dispatch.zig").onControl;
};

// ---------------------------------------------------------------------------
// Core outcome, cleanup, defect, cancellation, and scope primitives
// ---------------------------------------------------------------------------

/// Unexpected failure distinct from the application error type.
pub const Defect = @import("core/outcome.zig").Defect;
/// Terminal success, typed failure, defect, interruption, or cleanup failure.
pub const Exit = @import("core/outcome.zig").Exit;
/// Pure two-channel result; effect execution returns `Exit` instead.
pub const Result = @import("core/outcome.zig").Result;
/// Owns the array storage only; element ownership follows the producing contract.
pub const OwnedSlice = @import("core/outcome.zig").OwnedSlice;
/// Primary success, typed failure, defect, or interruption without finalizer details.
pub const PrimaryOutcome = @import("core/outcome.zig").PrimaryOutcome;
/// Typed release failure, release defect, or interrupted finalizer.
pub const CleanupFailure = @import("core/outcome.zig").CleanupFailure;
/// Require public imported payload ownership evidence at comptime.
pub const requireOwnedPayload = @import("core/outcome.zig").requireOwned;
/// Inline-first cleanup failure accumulator for `Scope.drain`.
pub const CleanupStorage = @import("core/outcome.zig").CleanupStorage;
/// Fixed-capacity cleanup failure buffer backed by sealed regional memory.
pub const CleanupBuffer = @import("core/cleanup_failures.zig").CleanupBuffer;
/// Pre-allocated pool of `CleanupBuffer` handles backed by `SlotPool`.
pub const CleanupPool = @import("core/cleanup_failures.zig").CleanupPool;
/// Pre-allocated pool of `Defect` leases backed by sealed regional memory.
pub const DefectPool = @import("core/defect_pool.zig").DefectPool;
/// Shared cancellation token for an Effect branch.
pub const Cancellation = @import("core/cancellation.zig").Cancellation;
/// Scope for resource finalizers and child lifetimes.
pub const Scope = @import("core/scope.zig").Scope;
/// Pre-allocated pool of `Scope` handles backed by sealed regional memory.
pub const ScopePool = @import("core/scope.zig").ScopePool;

// ---------------------------------------------------------------------------
// Core Effect kernel, DSL, resources, layers, concurrency, streams, execution
// ---------------------------------------------------------------------------

/// Lazy program specialized by success `A`, error `E`, and environment `R`.
pub const Effect = @import("core/effect.zig").Effect;
/// Contextual role adapters returning the exact existing Effect type.
pub const Dsl = @import("dsl.zig").Dsl;
/// Source-driven inference, typed captures, selectors, and pipeline stages.
pub const dsl = @import("dsl.zig");
/// Comptime sequencing helpers for effects sharing `E` and `R`.
pub const EffectBuilder = @import("core/effect.zig").EffectBuilder;
/// Scoped resource value paired with its release contract.
pub const ResourceValue = @import("core/resources.zig").ResourceValue;
/// Typed acquisition/release binding consumed by `EffectBuilder.using`.
pub const ResourceBinding = @import("core/resources.zig").ResourceBinding;
/// Build an acquisition/release binding for scoped use.
pub const resource = @import("core/resources.zig").resource;
/// Scoped service construction and provision.
pub const Layer = @import("core/layer.zig").Layer;
/// Typed, lazy stream of effectful elements.
pub const Stream = @import("core/stream.zig").Stream;
/// Scoped pull reader for a typed Stream.
pub const StreamReader = @import("core/stream.zig").StreamReader;
/// Typed stream chunk or chunk container.
pub const Chunk = @import("core/stream.zig").Chunk;
/// Typed consumer that folds a stream into one result.
pub const Sink = @import("core/sink.zig").Sink;
/// Structured child computation.
pub const Fiber = @import("core/concurrency.zig").Fiber;
/// Handle returned by `runAsync`; join or deinitialize pending work.
pub const AsyncRun = @import("core/async_run.zig").AsyncRun;
/// Run a lazy effect with its `R` environment and return `Exit(A, E)`.
pub const run = @import("core/async_run.zig").run;
/// Start an effect with the caller's environment and return its async handle.
pub const runAsync = @import("core/async_run.zig").runAsync;
/// Execute an effect with a run-scoped arena lease reset after `Scope.drain`.
pub const runFramed = @import("core/async_run.zig").runFramed;

test {
    _ = @import("core/outcome.zig");
    _ = @import("core/effect.zig");
    _ = @import("proofs.zig");
}

// ---------------------------------------------------------------------------
// Concurrency, synchronization, caching, and pooling primitives
// ---------------------------------------------------------------------------

/// Bounded or unbounded typed work queue primitive.
pub const Queue = @import("primitives/queue.zig").Queue;
/// `QueueError` cases: `shutdown`, etc.
pub const QueueError = @import("primitives/queue.zig").QueueError;
/// One-shot completion primitive carrying typed success or failure.
pub const Deferred = @import("primitives/deferred.zig").Deferred;
/// One-shot synchronization gate with a typed failure channel.
pub const Latch = @import("primitives/latch.zig").Latch;
/// Linear one-shot completion slot backed by sealed regional memory.
pub const Oneshot = @import("primitives/oneshot.zig").Oneshot;
/// Pre-allocated pool of `Oneshot` slots backed by `SlotPool`.
pub const OneshotPool = @import("primitives/oneshot.zig").OneshotPool;
/// Observable state cell for latest-value broadcast updates.
pub const Watch = @import("primitives/watch.zig").Watch;
/// I/O-aware weighted FIFO permit gate with a pre-allocated waiter table.
pub const Semaphore = @import("primitives/semaphore.zig").Semaphore;
/// Typed permit-gate error for invalid capacity, shutdown, or release.
pub const SemaphoreError = @import("primitives/semaphore.zig").SemaphoreError;
/// Fixed-bound keyed permit gate with independent per-partition semaphores.
pub const PartitionedSemaphore = @import("primitives/semaphore.zig").PartitionedSemaphore;
/// Typed publication/subscription bus with explicit capacity policy.
pub const PubSub = @import("primitives/pubsub.zig").PubSub;
/// `Overflow` cases: `backpressure`, `drop_oldest`, `drop_newest`, `reject`.
pub const PubSubOverflow = @import("primitives/pubsub.zig").Overflow;
/// Scoped finite-capacity callback publication with nonblocking overflow policy.
pub const CallbackPubSub = @import("primitives/pubsub.zig").CallbackPubSub;
/// Concurrent mutable reference with typed operations.
pub const Ref = @import("primitives/refs.zig").Ref;
/// Reference with serialized read-modify-write operations.
pub const SynchronizedRef = @import("primitives/refs.zig").SynchronizedRef;
/// Reference that publishes committed value changes to subscribers.
pub const SubscriptionRef = @import("primitives/refs.zig").SubscriptionRef;
/// Domain-tagged bounded cache backed strictly by a fixed `SlotPool` slab.
pub const Cache = @import("primitives/cache.zig").Cache;
/// Capacity and expiry configuration for `Cache` and `DependencyCache`.
pub const CacheConfig = @import("primitives/cache.zig").CacheConfig;
/// Provenance chosen before waiting: retained, shared in-flight, or newly loaded.
pub const CacheObservation = @import("primitives/cache.zig").CacheObservation;
/// Scoped dependency-aware cache backed by fixed `SlotPool` slabs.
pub const DependencyCache = @import("primitives/cache.zig").DependencyCache;
/// Domain-tagged bounded resource pool backed by a fixed `SlotPool` slab.
pub const Pool = @import("primitives/pool.zig").Pool;
/// Configuration record for `Pool`.
pub const PoolConfig = @import("primitives/pool.zig").PoolConfig;

// ---------------------------------------------------------------------------
// Services: console, clock, scheduling, telemetry, config, keys, time, cron
// ---------------------------------------------------------------------------

/// Caller-supplied console capability.
pub const Console = @import("services/console.zig").Console;
/// Console adapter writing directly into caller-provided `TextLease` handles.
pub const TextConsole = @import("services/console.zig").TextConsole;
/// Console adapter using caller-provided output and error writers.
pub const NativeConsole = @import("services/console.zig").NativeConsole;
/// Monotonic clock adapter backed by an injected `std.Io`.
pub const IoClock = @import("services/clock.zig").IoClock;
/// Runtime-selected clock capability.
pub const Clock = @import("services/clock.zig").Clock;
/// Runtime-selected random source capability.
pub const Random = @import("services/clock.zig").Random;
/// Explicitly advanced clock for deterministic schedulers and tests.
pub const ManualClock = @import("services/manual_clock.zig").ManualClock;
/// Typed recurrence decisions and schedule composition over injected time.
pub const Schedule = @import("services/schedule.zig");
/// Provider-backed logger with level filtering, redaction, and diagnostics.
pub const Logger = @import("services/telemetry.zig").Logger;
/// Provider-backed tracing lifecycle with begin, finish, and abandon hooks.
pub const Tracer = @import("services/telemetry.zig").Tracer;
/// `LogLevel` cases: `debug`, `info`, `warning`, `err`.
pub const LogLevel = @import("services/telemetry.zig").LogLevel;
/// Key/value diagnostic field carried into logging and tracing callbacks.
pub const Annotation = @import("services/telemetry.zig").Annotation;
/// Borrowed slice of structured annotations with zero heap allocation.
pub const Annotations = @import("services/telemetry.zig").Annotations;
/// Callback interface for redacting sensitive log/trace field values.
pub const Redactor = @import("services/telemetry.zig").Redactor;
/// Consumer-supplied zero-allocation diagnostic sink.
pub const DiagnosticSink = @import("services/telemetry.zig").DiagnosticSink;
/// Trace span identifier carried across log and tracing callbacks.
pub const SpanId = @import("services/telemetry.zig").SpanId;
/// Borrowed input to `Tracer.startSpan`.
pub const SpanStart = @import("services/telemetry.zig").SpanStart;
/// Input to `Tracer.finishSpan`.
pub const SpanFinish = @import("services/telemetry.zig").SpanFinish;
/// Primary span outcome: ok, err, defect, or interrupted.
pub const SpanOutcome = @import("services/telemetry.zig").SpanOutcome;
/// Borrowed log payload containing severity, text, annotations, and span id.
pub const LogRecord = @import("services/telemetry.zig").LogRecord;
/// Fixed-slot metric definitions and lock-free atomic recording.
pub const Metric = @import("services/telemetry.zig").Metric;
/// Schema-backed configuration over a provider-neutral byte source.
pub const Config = @import("services/config.zig");
/// Stable, versioned, length-delimited identities for persisted and routed work.
pub const PrimaryKey = @import("services/primary_key.zig");
/// Deadline that either never expires or becomes due at a wall-time instant.
pub const Deadline = @import("services/deadline.zig").Deadline;
/// Signed Unix nanosecond timestamp used by injected clock and deadline capabilities.
pub const WallInstant = @import("services/deadline.zig").WallInstant;
/// Wall-clock capability for retained absolute deadlines.
pub const WallClock = @import("services/deadline.zig").WallClock;
/// Nonnegative nanosecond duration used by time and scheduling APIs.
pub const Duration = @import("services/deadline.zig").Duration;
/// Validated nanosecond duration used by scheduling helpers.
pub const CheckedDuration = @import("services/duration.zig").Duration;
/// Pure Gregorian recurring-calendar evaluation over an injected zone capability.
pub const Cron = @import("services/cron.zig");
/// Weakly retained cache rejection stub (requires GC ephemerons).
pub const WeakCache = @import("services/weak_cache.zig").WeakCache;
/// Explicit marker that weak-key semantics require GC ephemerons.
pub const weak_cache_support = @import("services/weak_cache.zig").support;

// ---------------------------------------------------------------------------
// Encoding, Schema, HTTP, WebSocket, and Request batching
// ---------------------------------------------------------------------------

/// Bounded, incremental NDJSON records.
pub const Ndjson = @import("encoding/ndjson.zig");
/// Versioned binary envelope for a schema codec's binary representation.
pub const SchemaBinary = @import("encoding/schema_binary.zig");
/// Pure byte-representation schema adapter with explicit framing bounds.
pub const PureSchemaBinary = @import("encoding/schema_binary.zig").Pure;
/// Schema-derived binary payloads for explicitly supported Zig value shapes.
pub const TypedBinary = @import("encoding/typed_binary.zig");

/// Typed schema decoding and encoding through Effects.
pub const Schema = @import("schema.zig").Schema;
/// Decoded value retaining the source document and its ownership.
pub const Parsed = @import("schema.zig").Parsed;
/// Owned, structured codec failures.
pub const SchemaIssue = @import("schema/schema_issue.zig");
/// Immutable structural schema metadata AST.
pub const SchemaAst = @import("schema/schema_ast.zig");
/// Comptime record schema builder and field descriptors.
pub const SchemaBuilder = @import("schema/schema_builder.zig");
/// Staged record builder requiring fields and policy before `build`.
pub const SchemaRecordBuilder = @import("schema/schema_builder.zig").Builder;
/// Named tagged unions with compile-time checked constructors and tags.
pub const VariantSchema = @import("schema/variant_schema.zig");
/// Bounded typed JSON arrays composed from child codecs.
pub const ArraySchema = @import("schema/array_schema.zig");
/// Explicit tagged option codec distinct from JSON null and absent fields.
pub const OptionCodec = @import("schema/option_codec.zig");
/// Fixed-arity tuple composition for pure codecs.
pub const TupleCodec = @import("schema/tuple_codec.zig");
/// Lazy boxed structural composition for recursive Zig types.
pub const RecursiveSchema = @import("schema/recursive_schema.zig");
/// Bounded, lazy preparation of dynamic schema graphs.
pub const SchemaPreparation = @import("schema/internal/preparation.zig");
/// Encoded-shape metadata attached to codecs.
pub const SchemaRepresentation = @import("schema/internal/representation.zig");
/// Bounded JSON Schema export for declared encoded representations.
pub const JsonSchema = @import("schema/json_schema.zig");
/// Bidirectional codec interface specialized at comptime.
pub const Codec = @import("schema/codec.zig").Codec;
/// Pure codec callbacks reporting structured root issues without services.
pub const PureCodec = @import("schema/codec.zig").PureCodec;
/// Require actual public pure-direction evidence at comptime.
pub const requirePure = @import("schema/codec.zig").requirePure;
/// Primitive JSON codecs.
pub const JsonCodec = @import("schema/json_codec.zig");
/// Validated decimal text representation without lossy floating-point conversion.
pub const DecimalText = @import("schema/numeric_codec.zig").DecimalText;
/// Canonical decimal integer codec.
pub const IntegerCodec = @import("schema/numeric_codec.zig").integer;
/// Fixed-scale decimal arithmetic keeping exact signed coefficient.
pub const FixedDecimal = @import("schema/numeric_codec.zig").FixedDecimal;
/// Fixed-scale decimal text representation.
pub const FixedDecimalText = @import("schema/numeric_codec.zig").FixedDecimalText;
/// Codec for a fixed-scale decimal representation.
pub const FixedDecimalCodec = @import("schema/numeric_codec.zig").fixedDecimal;
/// Wall-clock instant codec encoded as canonical signed epoch nanoseconds.
pub const WallInstantCodec = @import("schema/numeric_codec.zig").wall_instant;
/// Owned bytes containing validated Base64 text.
pub const Base64Text = @import("schema/base64_codec.zig").Base64Text;
/// Codec for base64-encoded byte values.
pub const Base64Codec = @import("schema/base64_codec.zig").codec;
/// Versioned, data-only Exit representation.
pub const StoredOutcome = @import("schema/outcome_codec.zig");
/// Codec for typed success/failure/defect/interruption outcomes.
pub const TypedOutcomeCodec = @import("schema/typed_outcome_codec.zig").PayloadCodec;
/// Decoded durable terminal outcome with owned payloads.
pub const DecodedStoredOutcome = @import("schema/typed_outcome_codec.zig").DecodedExit;
/// Native record/object/sequence contracts with shared-runtime composition.
pub const NativeCodec = @import("schema/native_codec.zig");
/// Static required/optional/default native field declarations.
pub const NativeField = NativeCodec;
/// Staged native record builder with independent decoding/encoding environments.
pub const NativeRecordBuilder = NativeCodec.Builder;
/// Representation-generic domain failures and typed issue ownership mappings.
pub const DomainCodec = @import("schema/domain_codec.zig");
/// Exact decimal token ownership/arithmetic and bounded integer conversion.
pub const JsonNumberCodec = @import("schema/json_number_codec.zig");
/// Typed Unicode/enum/array/prefix/object validation with explicit pattern capabilities.
pub const JsonConstraints = @import("schema/json_constraints.zig");
/// Owning oneOf/anyOf/allOf candidates with invocation-local parse state.
pub const JsonAlternatives = @import("schema/json_alternatives.zig");
/// std.json-backed bounded writer and checked tree-free Effect adapters.
pub const JsonWriter = @import("schema/json_writer.zig");
/// Version-one owned diagnostic wire codec with explicit bounds.
pub const SchemaIssueCodec = @import("schema/issue_codec.zig");
/// Independent JSON input, preparation, and output limits.
pub const JsonSurface = @import("schema/json_surface.zig");

/// Managed HTTP requests over a caller-provided transport and I/O environment.
pub const Http = @import("http.zig");
/// Managed WebSocket session operations over a caller-provided transport.
pub const WebSocket = @import("websocket.zig");
/// Typed request payload or request record for batched resolution.
pub const Request = @import("request.zig").Request;
/// Typed batched request resolver with scoped shared loading.
pub const RequestResolver = @import("request_resolver.zig").Resolver;

// ---------------------------------------------------------------------------
// Persistence
// ---------------------------------------------------------------------------

/// Typed persistence error channel combining operation and provider failures.
pub const PersistenceError = @import("persistence/persistence_error.zig").Error;
/// Key/value store capability backed by caller-supplied R allocation.
pub const KeyValueStore = @import("persistence/key_value_store.zig").KeyValueStore;
/// `WriteAcknowledgement` cases: `committed`, `possibly_committed`.
pub const WriteAcknowledgement = @import("persistence/key_value_store.zig").WriteAcknowledgement;
/// Linearizable conditional compare-exchange store capability.
pub const ConditionalStore = @import("persistence/key_value_store.zig").ConditionalStore;
/// In-memory implementation of persistence capabilities.
pub const MemoryPersistence = @import("persistence/memory_persistence.zig").MemoryPersistence;
/// Schema-backed persistence definition with stable identity and codecs.
pub const Persistable = @import("persistence/persistable.zig").Persistable;
/// Staged persisted-Exit definition.
pub const PersistableBuilder = @import("persistence/persistence_builder.zig").Builder;
/// Typed result of reading a persisted value.
pub const PersistedResultRead = @import("persistence/persistable.zig").ReadResult;
/// Cache backed by a caller-supplied persistence capability.
pub const PersistedCache = @import("persistence/persisted_cache.zig").PersistedCache;
/// Typed result of reading the persisted cache.
pub const PersistedCacheRead = @import("persistence/persisted_cache.zig").Read;
/// Typed persisted-cache operation and provider failure.
pub const PersistedCacheFailure = @import("persistence/persisted_cache.zig").Failure;
/// Provider interface for rate-limit state and feedback.
pub const RateLimitStore = @import("persistence/rate_limiter.zig").Store;
/// Versioned rate-limit rule whose revision separates incompatible policies.
pub const RateLimitPolicy = @import("persistence/rate_limiter.zig").Policy;
/// Fixed-window adaptive rate limiter updated under the store gate.
pub const AdaptiveRateLimit = @import("persistence/rate_limiter.zig").Adaptive;
/// Monotonic-sequence feedback observation for rate limiting.
pub const RateLimitFeedback = @import("persistence/rate_limiter.zig").Feedback;
/// Feedback application result distinguishing fresh from stale updates.
pub const RateLimitFeedbackResult = @import("persistence/rate_limiter.zig").FeedbackResult;
/// In-memory implementation of rate-limit state.
pub const MemoryRateLimiter = @import("persistence/memory_rate_limiter.zig").MemoryRateLimiter;
/// Atomic deduplicating persisted queue with fenced claims.
pub const PersistedQueue = @import("persistence/persisted_queue.zig").Store;
/// In-memory provider for the persisted-queue contract.
pub const MemoryPersistedQueue = @import("persistence/memory_persisted_queue.zig").MemoryPersistedQueue;
/// Ordered partial-progress batch store capability.
pub const BatchStore = @import("persistence/batch_store.zig").BatchStore;

// ---------------------------------------------------------------------------
// RPC
// ---------------------------------------------------------------------------

/// Typed RPC failure channel.
pub const RpcError = @import("rpc/rpc_error.zig").Error;
/// Bounded, transport-neutral RPC envelopes.
pub const RpcEnvelope = @import("rpc/envelope.zig");
/// Length-prefixed RPC session interface.
pub const RpcSession = @import("rpc/session.zig").Session;
/// Server-side one-chunk streaming window.
pub const RpcStreamWindow = @import("rpc/session.zig").StreamWindow;
/// Bounds selected by a framed RPC session's caller.
pub const RpcSessionPolicy = @import("rpc/session.zig").Policy;
/// Unary RPC operation descriptor.
pub const RpcUnary = @import("rpc/protocol.zig").Unary;
/// Streaming RPC operation descriptor.
pub const RpcStreaming = @import("rpc/protocol.zig").Streaming;
/// Borrowed application metadata and correlation for one invocation.
pub const RpcContext = @import("rpc/protocol.zig").Context;
/// Closed static registry of RPC operation/handler pairs.
pub const RpcProtocol = @import("rpc/protocol.zig").Protocol;
/// Comptime RPC protocol builder with typed operations and framing.
pub const RpcProtocolBuilder = @import("rpc/protocol_builder.zig").ProtocolBuilder;
/// Typed RPC payload codec for the selected environment.
pub const RpcWireCodec = @import("rpc/wire_codec.zig").WireCodec;
/// Registry of active RPC session correlations.
pub const RpcSessionRegistry = @import("rpc/internal/session.zig").Registry;
/// Receive, decode, and deliver one unary RPC frame.
pub const RpcReceiveOne = @import("rpc/internal/session.zig").receiveOne;
/// Bounded registry for streaming RPC responses.
pub const RpcStreamRegistry = @import("rpc/internal/session.zig").StreamRegistry;
/// Receive one framed streaming RPC event.
pub const RpcReceiveStreamOne = @import("rpc/internal/session.zig").receiveStreamOne;
/// Single receiver dispatching both unary and streaming replies.
pub const RpcReceiveAnyOne = @import("rpc/internal/session.zig").receiveAnyOne;
/// Typed client for unary RPC operations.
pub const RpcUnaryClient = @import("rpc/client.zig").UnaryClient;
/// Typed client for streaming RPC operations.
pub const RpcStreamClient = @import("rpc/stream_client.zig").StreamClient;
/// Server dispatcher for framed streaming RPC calls.
pub const RpcStreamServer = @import("rpc/stream_server.zig").StreamServer;
/// Server dispatcher for framed unary RPC calls.
pub const RpcUnaryServer = @import("rpc/server.zig").UnaryServer;
/// Closed encoded server built from typed handler/codec bindings.
pub const RpcProtocolServer = @import("rpc/server.zig").ProtocolServer;
/// Typed middleware wrapping an RPC service.
pub const RpcMiddleware = @import("rpc/middleware.zig").Middleware;
/// Typed middleware and domain failure union.
pub const RpcMiddlewareFailure = @import("rpc/middleware.zig").Failure;
/// Reference union representation for middleware and domain errors.
pub const RpcMiddlewareErrorSchema = @import("rpc/middleware.zig").errorSchema;
/// Extend an operation's domain-error codec with the middleware case.
pub const RpcMiddlewareOperation = @import("rpc/middleware.zig").operation;
/// Incremental length-prefixed RPC frame parser with bounded buffering.
pub const RpcFramer = @import("rpc/framing.zig").Framer;
/// Caller-selected bounds for individual RPC frames and buffered bytes.
pub const RpcFramingLimits = @import("rpc/framing.zig").Limits;

// ---------------------------------------------------------------------------
// Transactional memory
// ---------------------------------------------------------------------------

/// Typed transaction operation and domain failure channel.
pub const TransactionError = @import("transactional/transaction_error.zig").Error;
/// Isolated in-memory transaction domain for cells of `T`.
pub const MemoryTransaction = @import("transactional/memory_transaction.zig").Domain;
/// In-memory transaction success, failure, or retry decision.
pub const TransactionDecision = @import("transactional/memory_transaction.zig").Decision;
/// Process-local serializable transaction domain.
pub const TransactionDomain = @import("transactional/transaction.zig").Domain;
/// Success, typed failure, retry, or defect from atomic evaluation.
pub const TransactionAtomicDecision = @import("transactional/transaction.zig").Decision;
/// Transactional reference read and written through a journal.
pub const TransactionRef = @import("transactional/transaction.zig").Ref;
/// Comptime transactional descriptions composed against a journal.
pub const TransactionBuilder = @import("transactional/transaction_builder.zig");
/// Bounded transactional chunk of typed elements.
pub const TransactionChunk = @import("transactional/tx_chunk.zig").Chunk;
/// Transactional bounded queue.
pub const TransactionQueue = @import("transactional/tx_queue.zig").Queue;
/// Transactional one-shot completion cell.
pub const TransactionDeferred = @import("transactional/tx_deferred.zig").Deferred;
/// Permit counter whose acquire and release participate in one journal.
pub const TransactionSemaphore = @import("transactional/tx_semaphore.zig").Semaphore;
/// Transactional lock keyed by a caller-defined owner type.
pub const TransactionReentrantLock = @import("transactional/tx_reentrant_lock.zig").ReentrantLock;
/// Transactional bounded priority queue with a comptime comparator.
pub const TransactionPriorityQueue = @import("transactional/tx_priority_queue.zig").PriorityQueue;
/// Transactional hash map whose changes commit atomically.
pub const TransactionHashMap = @import("transactional/tx_hash_map.zig").HashMap;
/// Transactional set whose changes commit atomically.
pub const TransactionHashSet = @import("transactional/tx_hash_set.zig").HashSet;
/// Transactional publication/subscription state.
pub const TransactionPubSub = @import("transactional/tx_pub_sub.zig").PubSub;
/// Transactional reference with observable committed changes.
pub const TransactionSubscriptionRef = @import("transactional/tx_subscription_ref.zig").SubscriptionRef;
/// Await committed version changes and invalidate observers.
pub const TransactionAwaitAndInvalidate = @import("transactional/observation.zig").awaitAndInvalidate;
/// Stream of committed transactional changes after a revision.
pub const TransactionChangesAfter = @import("transactional/stream.zig").changesAfter;
/// Typed failure when observing transactional revisions.
pub const TransactionObservationError = @import("transactional/observation.zig").Error;

// ---------------------------------------------------------------------------
// Event log & projections
// ---------------------------------------------------------------------------

/// Typed event-log operation and provider failure channel.
pub const EventLogError = @import("eventlog/event_log_error.zig").Error;
/// Typed event identity, schema, and version definition.
pub const EventDefinition = @import("eventlog/event.zig").Event;
/// Comptime event definitions and codecs.
pub const EventBuilder = @import("eventlog/event_builder.zig");
/// Closed group of typed event definitions.
pub const EventGroup = @import("eventlog/event.zig").Group;
/// Typed replay over authoritative journal pages.
pub const EventProjection = @import("eventlog/projection.zig");
/// Projection case helpers.
pub const EventProjectionCases = @import("eventlog/projection_cases.zig");
/// Data-only replica protocol messages.
pub const EventReplicaMessage = @import("eventlog/event_log_message.zig");
/// Replaceable replication, cursor, session, and protection boundaries.
pub const EventReplicaRemote = @import("eventlog/event_log_remote.zig");
/// Compaction proof boundary.
pub const EventCompaction = @import("eventlog/event_log_remote.zig").Compaction;
/// Borrowed replication conflict facts.
pub const EventReplicaConflict = @import("eventlog/event_log_remote.zig").Conflict;
/// Application-defined conflict resolution handler.
pub const EventReplicaConflictHandler = @import("eventlog/event_log_remote.zig").ConflictHandler;
/// In-memory replica cursor implementation.
pub const MemoryEventReplicaCursor = @import("eventlog/memory_replica_cursor.zig").MemoryReplicaCursor;
/// Imports encoded replica events with typed validation.
pub const EventReplicaImporter = @import("eventlog/replication.zig").Importer;
/// Import encoded replica events and invalidate observers.
pub const EventImportAndInvalidate = @import("eventlog/observation.zig").importAndInvalidate;
/// Typed error while observing event-log changes.
pub const EventObservationError = @import("eventlog/observation.zig").Error;
/// Typed reason an event-log observer must invalidate or resynchronize.
pub const EventObservationCause = @import("eventlog/observation.zig").ObservationCause;
/// Append locally and invalidate observers only after acknowledgement.
pub const EventAppendAndInvalidate = @import("eventlog/observation.zig").appendAndInvalidate;
/// Typed error while appending and invalidating observers.
pub const EventAppendObservationError = @import("eventlog/observation.zig").AppendObservationError;
/// Compose event handling with append and observer invalidation.
pub const EventLogHandleAndAppend = @import("eventlog/event_log.zig").handleAndAppend;
/// Encode event payload before invoking handler, then append and invalidate.
pub const EventLogHandleAndAppendEncoded = @import("eventlog/event_log.zig").handleAndAppendEncoded;
/// Ordered event journal interface.
pub const EventJournal = @import("eventlog/event_journal.zig").Journal;
/// Replay events from a journal before following live changes.
pub const EventJournalCatchUp = @import("eventlog/journal_stream.zig").catchUp;
/// Borrowed event proposal accepted by a journal provider.
pub const EventProposal = @import("eventlog/event_journal.zig").Proposal;
/// Sequential journal cursor position.
pub const EventCursor = @import("eventlog/event_journal.zig").Cursor;
/// Caller-selected limits for a bounded event-journal page.
pub const EventReadPolicy = @import("eventlog/event_journal.zig").ReadPolicy;
/// Owned event page with continuation cursor and `more` flag.
pub const EventReadPage = @import("eventlog/event_journal.zig").ReadPage;
/// Journal acknowledgement of an accepted event append.
pub const EventAppendAcknowledgement = @import("eventlog/event_journal.zig").AppendAcknowledgement;
/// Encoded journal entry with stable tag, event identity, and replay cursor.
pub const EventEntry = @import("eventlog/event_journal.zig").Entry;
/// In-memory event journal provider.
pub const MemoryEventJournal = @import("eventlog/memory_event_journal.zig").MemoryEventJournal;
/// Atomic compare-and-publish projection checkpoint store.
pub const AtomicProjectionCheckpoint = @import("eventlog/projection_checkpoint.zig").AtomicCheckpointStore;
/// Owned state and cursor read from an atomic projection checkpoint store.
pub const ProjectionCheckpoint = @import("eventlog/projection_checkpoint.zig").Checkpoint;
/// Expected cursor revision used by atomic projection publication.
pub const ProjectionCheckpointRevision = @import("eventlog/projection_checkpoint.zig").Revision;
/// Atomic publication acknowledgement including conflict and uncertainty.
pub const ProjectionCheckpointCommit = @import("eventlog/projection_checkpoint.zig").CommitResult;
/// In-memory projection checkpoint provider.
pub const MemoryProjectionCheckpoint = @import("eventlog/memory_projection_checkpoint.zig").MemoryProjectionCheckpoint;

// ---------------------------------------------------------------------------
// Reactivity & atoms
// ---------------------------------------------------------------------------

/// Completed asynchronous operation outcome and interruption status.
pub const AsyncResult = @import("reactivity/async_result.zig").AsyncResult;
/// Revisioned invalidation subscriptions with caller-owned I/O and memory.
pub const InvalidationRegistry = @import("reactivity/invalidation_registry.zig").Registry;
/// Typed invalidation error from the reactive registry.
pub const InvalidationError = @import("reactivity/invalidation_registry.zig").Error;
/// Subscription notice: changed revision or requirement to resynchronize.
pub const InvalidationNotice = @import("reactivity/invalidation_registry.zig").Notice;
/// Observable query state exposed to reactive subscribers.
pub const ReactiveQueryState = @import("reactivity/query.zig").State;
/// Typed failure channel for reactive query evaluation.
pub const ReactiveQueryError = @import("reactivity/query.zig").Error;
/// Compile-time paired query refresh operation.
pub const ReactiveQueryRefresh = @import("reactivity/query.zig").refresh;
/// Stale-while-revalidate query refresh using injected clock and scoped permit.
pub const ReactiveQueryRefreshIfStale = @import("reactivity/query.zig").refreshIfStale;
/// Scoped fiber pump coalescing reactive query invalidations.
pub const ReactiveQueryPump = @import("reactivity/query.zig").pump;
/// Mutable atom reference with subscription state.
pub const AtomRef = @import("reactivity/atom_ref.zig").AtomRef;
/// Bounded graph of reactive dependencies.
pub const ReactiveDependencyGraph = @import("reactivity/internal/dependency_graph.zig").Graph;
/// Explicit limits on reactive graph nodes and dependencies per node.
pub const ReactiveGraphLimits = @import("reactivity/internal/dependency_graph.zig").Limits;
/// Restricted actual-read programs with atomic publication.
pub const AtomProgram = @import("reactivity/atom_program.zig");
/// Registry of typed atom definitions and subscription state.
pub const AtomRegistry = @import("reactivity/atom_registry.zig").Registry;
/// Checked registry, graph, and invalidation failures.
pub const AtomRegistryError = @import("reactivity/atom_registry.zig").Error;
/// Typed reactive atom definition.
pub const Atom = @import("reactivity/atom.zig").Atom;
/// Comptime reactive atom builder.
pub const AtomBuilder = @import("reactivity/atom_builder.zig").AtomBuilder;
/// Atom write result distinguishing committed state from notification loss.
pub const AtomMutation = @import("reactivity/atom.zig").Mutation;
/// Encoded reactive state transfer snapshots.
pub const ReactiveHydration = @import("reactivity/hydration.zig");
/// RPC-backed reactive query and mutation composition.
pub const ReactiveRpc = @import("reactivity/atom_rpc.zig");
/// Persisted atom composition keeping storage ack distinct from invalidation.
pub const ReactivePersistence = @import("reactivity/atom_persistence.zig");

// ---------------------------------------------------------------------------
// Durable workflows
// ---------------------------------------------------------------------------

/// `OperationError` tagged choice for workflows.
pub const WorkflowOperationError = @import("workflow/workflow_error.zig").OperationError;
/// Typed completed workflow outcome stored by the engine.
pub const WorkflowCompleted = @import("workflow/workflow_error.zig").Completed;
/// Typed, versioned workflow activity definition.
pub const WorkflowActivity = @import("workflow/activity.zig").Activity;
/// Closed registry of versioned workflow activities.
pub const WorkflowActivityRegistry = @import("workflow/activity.zig").Registry;
/// Typed, versioned workflow definition and handler.
pub const Workflow = @import("workflow/workflow.zig").Workflow;
/// Durable workflow handle carrying payload, success, and error identity.
pub const WorkflowHandle = @import("workflow/workflow.zig").Handle;
/// Closed registry of workflow definitions.
pub const WorkflowRegistry = @import("workflow/workflow.zig").Registry;
/// Comptime workflow definition and step builder.
pub const WorkflowBuilder = @import("workflow/workflow_builder.zig").WorkflowBuilder;
/// Comptime workflow activity builder.
pub const WorkflowActivityBuilder = @import("workflow/activity_builder.zig").ActivityBuilder;
/// Replay or execute and record a workflow activity.
pub const WorkflowRunActivity = @import("workflow/activity_execution.zig").runRecorded;
/// Previously recorded activity Exit consulted during replay.
pub const WorkflowRecordedActivity = @import("workflow/activity_execution.zig").Recorded;
/// Typed failure while running or replaying an activity.
pub const WorkflowActivityRunError = @import("workflow/activity_execution.zig").RunError;
/// Durable compensation metadata and journal boundary.
pub const WorkflowCompensation = @import("workflow/compensation.zig");
/// Replay or execute and record a compensation attempt.
pub const WorkflowRunCompensation = @import("workflow/compensation.zig").runRecorded;
/// Run the highest-ordinal outstanding compensation.
pub const WorkflowRunNextCompensation = @import("workflow/compensation.zig").runNextPending;
/// Drain registered compensations in reverse registration order.
pub const WorkflowRunAllCompensations = @import("workflow/compensation.zig").runAllPending;
/// In-memory compensation journal provider.
pub const MemoryWorkflowCompensation = @import("workflow/memory_compensation.zig").MemoryCompensation;
/// Stable branch identities and durable fan-out/race decisions.
pub const WorkflowDurableParallel = @import("workflow/durable_parallel.zig");
/// In-memory journal for durable parallel branches.
pub const MemoryWorkflowParallelJournal = @import("workflow/memory_parallel_journal.zig").MemoryParallelJournal;
/// Workflow queue composition over `PersistedQueue` and durable deferred results.
pub const WorkflowDurableQueue = @import("workflow/durable_queue.zig");
/// Typed client for submitting and observing workflows.
pub const WorkflowProxy = @import("workflow/workflow_proxy.zig").Proxy;
/// Provider contract for durable deferred completions.
pub const WorkflowDurableDeferred = @import("workflow/durable_deferred.zig").Store;
/// Execution-specific durable signal descriptor.
pub const WorkflowSignal = @import("workflow/durable_deferred.zig").Signal;
/// Provider contract for durable parent/child workflow relationships.
pub const WorkflowChildStore = @import("workflow/child_store.zig").Store;
/// Durable parent/child execution relationship.
pub const WorkflowChildLink = @import("workflow/child_store.zig").Link;
/// Recorded child execution awaiting a terminal outcome.
pub const WorkflowChildPending = @import("workflow/child_store.zig").Pending;
/// In-memory child-workflow relationship store.
pub const MemoryWorkflowChildStore = @import("workflow/memory_child_store.zig").MemoryChildStore;
/// Child completion and parent wake composition.
pub const WorkflowChildWake = @import("workflow/child_wake.zig");
/// In-memory durable-deferred provider.
pub const MemoryWorkflowDurableDeferred = @import("workflow/memory_durable_deferred.zig").MemoryDurableDeferred;
/// Provider contract for durable workflow timers.
pub const WorkflowDurableClock = @import("workflow/durable_clock.zig").Store;
/// In-memory durable-clock provider.
pub const MemoryWorkflowDurableClock = @import("workflow/memory_durable_clock.zig").MemoryDurableClock;
/// Data-only workflow identities and states.
pub const WorkflowTypes = @import("workflow/workflow_types.zig");
/// Durable workflow engine provider contract.
pub const WorkflowEngine = @import("workflow/workflow_engine.zig").WorkflowEngine;
/// Typed workflow-engine operation and provider failure.
pub const WorkflowEngineError = @import("workflow/workflow_engine.zig").Error;
/// In-memory workflow-engine provider.
pub const MemoryWorkflowEngine = @import("workflow/memory_workflow_engine.zig").MemoryWorkflowEngine;

// ---------------------------------------------------------------------------
// Clustering
// ---------------------------------------------------------------------------

/// Typed cluster operation and provider failure channel.
pub const ClusterError = @import("cluster/cluster_error.zig").Error;
/// Typed entity definition and handler for routed messages.
pub const ClusterEntity = @import("cluster/entity.zig").Entity;
/// Closed registry of typed clustered entities.
pub const ClusterEntityRegistry = @import("cluster/entity.zig").Registry;
/// Comptime clustered entity definition and handler builder.
pub const ClusterEntityBuilder = @import("cluster/entity_builder.zig").EntityBuilder;
/// Linearizable cluster entity ownership and fencing capability.
pub const ClusterOwnership = @import("cluster/cluster_capabilities.zig").Ownership;
/// In-memory cluster ownership and fencing provider.
pub const MemoryClusterOwnership = @import("cluster/memory_cluster.zig").MemoryOwnership;
/// Scoped entity resource acquisition and release.
pub const ClusterEntityResource = @import("cluster/entity_resource.zig").EntityResource;
/// Cluster entity resource plan definitions.
pub const ClusterEntityResourcePlan = @import("cluster/entity_resource_plan.zig");
/// Run work under a fenced singleton lease.
pub const ClusterWithSingletonLease = @import("cluster/singleton.zig").withLease;
/// Versioned recurring cluster schedule.
pub const ClusterSchedule = @import("cluster/cluster_schedule.zig").Schedule;
/// Typed client for sending requests to a clustered entity.
pub const ClusterEntityProxy = @import("cluster/entity_proxy.zig").Proxy;
/// Logical cluster identities and ownership data.
pub const ClusterTypes = @import("cluster/cluster_types.zig");
/// Fenced deduplicating cluster message store capability.
pub const ClusterMessageStore = @import("cluster/message_store.zig").MessageStore;
/// Caller-selected message claim count and lease deadline.
pub const ClusterClaimPolicy = @import("cluster/message_store.zig").ClaimPolicy;
/// Saved streaming reply chunk descriptor.
pub const ClusterSavedChunk = @import("cluster/message_store.zig").SavedChunk;
/// Caller-selected bounds for chunk count and encoded bytes.
pub const ClusterChunkPolicy = @import("cluster/message_store.zig").ChunkPolicy;
/// Owned page of saved reply chunks with next sequence and continuation flag.
pub const ClusterChunkPage = @import("cluster/message_store.zig").ChunkPage;
/// Typed result of reading saved reply chunks.
pub const ClusterChunkRead = @import("cluster/message_store.zig").ChunkRead;
/// `ChunkWrite` cases: `recorded`, `already_recorded`, `stale_claim`, `possibly_recorded`.
pub const ClusterChunkWrite = @import("cluster/message_store.zig").ChunkWrite;
/// `ChunkAck` cases for saved reply chunks.
pub const ClusterChunkAck = @import("cluster/message_store.zig").ChunkAck;
/// Owned message accepted for processing under an ownership lease.
pub const ClusterClaimedMessage = @import("cluster/message_store.zig").ClaimedMessage;
/// `Completion` tagged choice for cluster messages.
pub const ClusterMessageCompletion = @import("cluster/message_store.zig").Completion;
/// In-memory cluster message-store provider.
pub const MemoryClusterMessageStore = @import("cluster/memory_message_store.zig").MemoryMessageStore;
/// Run a typed handler and save its full Exit under the claim's ownership fence.
pub const ClusterServeClaim = @import("cluster/runner.zig").serveClaim;
/// Run a claimed batch with bounded caller-supplied concurrency.
pub const ClusterServeClaims = @import("cluster/runner.zig").serveClaims;
/// Claim up to policy limit and execute sequentially until fenced or uncertain.
pub const ClusterClaimAndServe = @import("cluster/runner.zig").claimAndServe;
/// Progress report for a bounded cluster-message processing batch.
pub const ClusterBatchProgress = @import("cluster/runner.zig").BatchProgress;
/// Typed failure while running clustered entities.
pub const ClusterRunnerError = @import("cluster/runner.zig").Error;
/// Workflow engine backed by cluster messaging.
pub const ClusterWorkflowEngine = @import("cluster/cluster_workflow_engine.zig").ClusterWorkflowEngine;
/// Cluster message selecting a workflow run or control operation.
pub const ClusterWorkflowCommand = @import("cluster/cluster_workflow_engine.zig").Command;
/// Typed reply to a cluster workflow command.
pub const ClusterWorkflowReply = @import("cluster/cluster_workflow_engine.zig").Reply;
