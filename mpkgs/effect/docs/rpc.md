# RPC

RPC is the current implementation family, following the current
`crates/effect/src/rpc` sources. The existing typed operations, handler registry,
Schema codecs and framing are reused throughout. Unary server dispatch,
heterogeneous protocols/in-process channels, prepared memory/wire, incremental
envelope decoding, streaming producer/handler and stream opening, and initial
middleware/service adapters now have concrete compile/link evidence.
The required implementation, test/example source and compilation milestone is
complete. Runtime execution remains deferred under the full-plan gate; see
[source closure evidence](../../../scratch/plans/mojo-effect-core-2026-12-06/evidence/rpc-source-closure.md).

The caller supplies runtime capabilities and allocation authority through `R`.
In-process unary channels use the actual handler environment and check its type
before dispatch. Streaming provider work uses explicit caller-selected memory
and the existing Effect/resource kernels. These adapters start no ambient
runtime. Captures, request/response buffers and retained protocol records remain
owned by the selected authority. Domain, schema, wire, admission and provider
errors retain their separate typed channels.

`RpcEnvelopeDecoder(policy, memory).push(bytes)` reuses the incremental frame
decoder and the existing JSON/schema parser. It accepts fragmented input and
returns an owning `Outcome` of envelopes or `RpcWireFailure`. A failure retains
envelopes completed earlier in that input; subsequent pushes return the poisoned
session error. The concrete decoder consumer compiles and links.

All current test/example consumers are compiled only. Runtime execution remains
deferred under the whole-plan gate. Each `build-rpc-<consumer>` task builds one
consumer; `build-rpc` groups those compile-only tasks. Existing task granularity
is retained.

## Public operation families

| API | Responsibility |
| --- | --- |
| `RpcOperation[Q,A,E]`, `RpcHandler[Q,A,E,R]` | Keep request, success and domain-error codecs distinct; invoke a typed cold handler in its selected environment. |
| `RpcClient`, `HasRpcChannel`, `RpcChannel` | Admit a call, encode one request, exchange framed bytes, validate correlation/operation/version and decode success or domain failure. |
| `RpcUnaryServer` | Decode one request, invoke the original handler and encode its success/domain reply. Defects, interruption and compound failures remain full Effect failures. |
| `RpcProtocol`, `InProcessRpcProtocolChannel` | Register heterogeneous typed operations with checked identity/version/kind conflicts and dispatch through the same unary server. |
| `InProcessRpcChannel`, `SharedEnvironment` | Retain an explicit service environment independently of the caller's type, with no application-environment copy. |
| `RpcEnvelope`, `RpcEnvelopeDecoder` | Encode/decode the canonical framed wire and retain the valid prefix of an incremental decoding failure. |
| `PreparedRpcMemory`, `PreparedRpcWire`, `PreparedRpcClient` | Pre-admit exchange, request/response buffers, wire controls and transport capacity before request encoding. |
| `PreparedInProcessRpcChannel`, `PreparedRpcHandler` | Execute a native typed handler using the same admitted exchange and prepared wire. |
| `RpcStreamOperation`, `RpcStreamClient`, `RpcStreamReader` | Open a session and consume typed chunks/terminal values with explicit acknowledgement and cancellation. |
| `RpcStreamProducer`, `RpcStreamHandler`, `RpcStreamServer` | Produce and serve chunks, wait for the matching ACK, and close accepted sessions through the existing resource engine. |
| `RpcStreamProtocol` | Register heterogeneous stream handlers and dispatch a complete initial frame without losing it. |
| `RpcClientMiddleware`, `RpcServerMiddleware`, `RpcStreamMiddleware` | Compose typed before/after transformations while preserving the underlying domain and provider errors. |
| `RpcServiceMiddleware` | Acquire a service, project a handler environment and retain acquisition resources through the whole handler or stream-serving lifetime. |
| `RpcProtocolGroup` | Group existing unary and stream protocols without erasing their provider/session types. |

These names are available through `effect.rpc`; the package facade also exports
the public families. The implementation remains organized under `rpc/prepared`,
`rpc/streaming` and `rpc/middleware` rather than a flat implementation file.

## Unary calls and service environments

Create an operation from an explicit stable operation ID, version, request codec,
success codec, domain-error codec and parse limits. A handler callback accepts
exactly its operation's `Q` and returns `Effect[A,E,R]`. Replacing a domain-error
codec preserves the operation identity and its other codec roles.

The application implements `HasRpcChannel`. Its channel's `exchange` produces a
cold Effect for the actual caller environment; it does not start a runtime or
borrow a temporary caller environment into a background task. `RpcClient.call`
and `call_with_storage` receive the selected construction/scoped-execution
authorities, request, call ID and metadata. The client reserves its real transport
terminal and full-cause translation controls before claiming the affine input.
The in-flight permit remains protected through transport and reply decoding.

`RpcUnaryServer.handle_with_storage` likewise admits the real handler terminal
and mapper before claiming bytes. It evaluates the original handler graph with
its own capacity policy, then translates its outcome. An unknown or oversized
prepared cleanup bound refuses before polling that handler.

An in-process channel can retain `SharedEnvironment[ServiceR]` while its caller
uses a different `ApplicationR`. The supplied `ServiceR` is moved into selected
storage once. Aliases retain that owner; they do not clone arbitrary application
state. The Mojo adapter holds an existing FIFO semaphore permit across each
mutable service-environment invocation. This explicit ownership adaptation
protects the `mut R` borrow through suspension and driver-loss settlement.
Existing same-environment constructors remain available.

The standalone [RPC service example](../examples/rpc_service.mojo) creates a
stateful service, stored in-process channel and typed client from one application
memory plan. It contains a successful request and an expected domain rejection.
It imports library modules, not test helpers. Its evaluation boundary is explicit;
the current build checks compile the example without executing it.

## Prepared exchanges

`PreparedRpcCapacity` selects concurrently retained exchanges and separate request
and response byte capacities. `PreparedRpcMemory.prepare` acquires their real
backing at startup. `try_admit` returns a single owning exchange; dropping it
returns the row to the same pool. No dynamic fallback silently increases its
capacity.

Prepared wire encoding and decoding reuse the existing frame algorithm,
JSON writer and schema parser. Header validation distinguishes malformed
envelopes, operation/revision/correlation problems, missing/extra frames, schema
issues and physical backing refusal. Request and response ownership are distinct;
the provider must return the same admitted exchange with response bytes set.
Prepared handler and channel operation roles are checked at the public call
boundary, including the exact exchange result and backend failure type.

The prepared client borrows counted request/channel/metadata owners and retains
checked aliases before dispatch. It admits transport capacity before running the
request codec. A response-memory refusal retains the actual call ID. Transport
uncertainty retains the original backend error, including an explicit retention
failure if the call metadata cannot be cloned. An already-requested cancellation
wins before response decoding, while accepted native work is still settled and
reported cleanup custody is preserved.

## Acknowledged streaming

A stream operation has four independent codecs: request, chunk, terminal and
domain error. `RpcStreamSession` provides ordered send/receive/close operations
using explicit provider memory; the connector is selected through the caller's
capability. `RpcStreamReader` retains only reply codecs and session state, so its
type and lifetime do not depend on the consumed request type.

`next` returns either a checked positive sequence with a chunk or the terminal
value. A delivered chunk sets the outstanding ACK. Another `next` refuses until
`acknowledge` successfully sends that exact sequence. Reader aliases share one
consumer state; a rejected competing invocation cannot clear another invocation's
claim. ACK uncertainty retains the sequence and backend detail. Terminal,
cancelled and failed states remain distinct.

The server waits for the matching ACK before another producer pull. A terminal
value or domain failure ends production. Cancellation and failures use the
existing scoped resource path to settle and close accepted work; a close failure
is retained alongside the primary failure. Neither normal no-op cleanup nor
successful cleanup settlement adds a synthetic failure or a new allocation.

## Middleware and allocation authority

Client middleware separates before, original client/domain/backend, and after
errors. Server middleware runs its after transformation only on success. Stream
middleware transforms each chunk and terminal through their distinct roles.
Prepared phase terminals and full-cause mapper controls are admitted before
input consumption and user callbacks; graph state alone is not an admission.

`RpcServiceMiddleware.new` reuses an existing acquisition Effect with that
Effect's lexical resource lifetime. `from_body` receives a real acquisition
scope. `apply` makes that child scope parent-owned before publishing the service,
then keeps it alive through the projected handler. `serve_stream` wraps the whole
serving Effect, including accepted-session close, rather than only producer
construction. `RpcServiceMiddlewareExecution` retains separate acquisition and
combined-error execution authorities. `RpcServiceMiddlewareStreamOptions`
retains the actual session, policy and serving execution authority.

R-backed captures, exchange rows, encoded data and cleanup controls retain their
actual selected backing. Physical refusal is reported through the selected
typed policy or the full Effect refusal channel; no invented domain error or
replacement environment is used. Mojo standard-library/MAX facilities and the
existing Effect graph, resource, semaphore and scope kernels remain the default.
There is no custom FFI runtime in these RPC adapters.

## Definition validation

`OperationId` and `RpcCallId` are distinct textual types retaining immutable
`EncodedBytes`. Their checked constructors reject names that are empty after
Rust-compatible Unicode whitespace trimming, and names containing Unicode
control characters. They preserve the supplied bytes, including valid leading
and trailing spaces. Operation identity comes from the application; type names
and source locations do not become wire IDs. The byte-input constructor also
rejects invalid UTF-8 as an invalid character.

`RpcVersion` accepts an explicit nonzero `UInt32`. `RpcOperationKind` preserves
the unary/stream distinction. `RpcOperationSpec` retains the operation ID,
version, and kind with checked ownership cloning.

`RpcRegistry[capacity].prepare(memory)` admits its entire fixed table in the
selected prepared memory. Registration distinguishes duplicate ID/version
from an incompatible kind for that same ID/version. A full table reports the
actual `MemoryError` before changing any existing entry. Required ownership
clones finish before insertion. `kind` performs borrowed lookup; `spec_at`
returns checked retained specifications in ID/version order. `try_clone(memory)`
creates a separate table rather than sharing mutable registry authority.

The source fixture `tests/rpc/definition.mojo` verifies retained textual
identity, blank/control rejection, explicit version selection, duplicate/kind
conflicts, physical table refusal without mutation, independent cloning,
sorted version inspection, and zero remaining prepared occupancy. These are
definition-level checks; they do not demonstrate an executable RPC call.
