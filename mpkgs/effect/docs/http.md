# HTTP transport ownership

HTTP is a transport capability selected by the application environment. The
[workflow source](../examples/http_workflow.mojo) supplies a concrete bounded
polling provider and caller-provided R, using the same public contracts a native
client adapter implements. The reference provider returns fixed text; it opens
no sockets. The library retains the selected provider and its owned operations,
rather than installing a process-global HTTP client.

Contracts follow the current [Rust HTTP source](../../../crates/effect/src/http.rs)
and its [request memory](../../../crates/effect/src/http/request_memory.rs),
[headers](../../../crates/effect/src/http/headers.rs),
[body memory](../../../crates/effect/src/http/body_memory.rs),
[body owner](../../../crates/effect/src/http/body_owner.rs) and
[transport future](../../../crates/effect/src/http/transport_future.rs) companions.
Runtime behavior remains unverified for current edits.

## Requests and immutable headers

`HttpRequestMemory` prepares independent URL, extension-method and body pools.
`HttpRequestMemoryCapacity` supplies their live counts and per-field byte limits.
`url`, `url_parts`, `extension_method` and `body` admit owned immutable payloads
in selected memory. `url_parts` checks total length with overflow detection before
copying. `HttpRequest` owns URL and `RequestOptions`, whose actual fields are
method, headers and optional body. The options type does not add a timeout or
implicit body-size policy beyond its selected storage.

`HttpMethod` distinguishes Get, Head, Post, Put, Delete, Patch, Options and an
owned extension token. `get()` and the other standard constructors allocate no
extension payload; `extension` retains its explicitly admitted text. Method,
request, options and immutable field `try_clone()` methods retain real owners
fallibly. Extension-method and URL text preserve supplied valid UTF-8, including
empty strings; no extra URL, nonblank or HTTP-token validation is implied.
`HttpStatus` wraps the provider's numeric code; `is_success()` checks 200–299.

`HttpHeadersMemory` prepares fixed tables and key/value payloads.
`HttpHeadersBuilder.insert` checks all selected bounds before changing the table;
an oversized or refused insertion leaves its prior contents intact. Replacing
an existing exact key preserves its position. Identity and lookup are exact,
case-sensitive UTF-8 comparisons as in the current source. `finish()`/`seal()`
returns immutable `HttpHeaders`; `get`, ordered iteration, `key_at` and
`value_at` borrow retained text. The memory descriptor can be released while
immutable fields remain alive through their physical owners.

## Native transport capability

Mojo `HttpTransport` selects concrete associated `Body`, native response `Error`
and owned `Send: PendingOperation` types. `HasHttpTransport` exposes the selected
provider through `R.http_transport()`. `send` consumes `HttpRequest` and admitted
`PreparedHttpResponse[Body, Error]`, receives the run cancellation context and
selected memory, and can refuse admission with `MemoryError` before native work.
An accepted Send owns every retained native handle until settlement.
`check_http_transport[T]()` verifies its exact response and transport-error types.

The native success is `HttpResponse[Body, Error]`; the error is
`HttpTransportError[Error]`, distinguishing a provider `Defect` from an acquired
response rejected after completed body retirement. Mojo specializes the concrete
body/provider types instead of reproducing Rust's trait-object layout.

`PreparedTransportFuture.reserve` admits an operation record before acquiring
native input. `bind` transfers that input without invoking its factory or making
another reservation. First poll invokes the factory once. Accepted operation
owners remain retained until native settlement, including driver loss and drop.
The workflow demonstrates this source contract with a fixed response provider.
`reserve_with_factory` also admits an owned runtime factory capture in that
same state; it preserves cold bind and once-only factory invocation rather than
requiring all provider factories to be compile-time thin functions.
Runtime captures implement `TransportFactory` with associated `Input` and
`Operation` and consuming `create`. For operations with no acquired input,
`TransportFuture` also provides `prepare` and `prepare_with_factory` in its
`NoneType` input specialization. Acquired native ownership uses reserve then bind.

## Response preparation and rejection

`HttpResponseStorage.reserve` admits response controls, close ownership,
cancellation links and cleanup records before native acquisition. Its concurrent
read limit is explicit. `PreparedHttpResponse.reserve` additionally admits the
header builder and immutable header owner. Its nonraising metadata-fill callback
returns a typed refusal or defect.

A rejected acquired body is aborted and closed before publication of
`HttpResponseRejection`. That record retains the original cause and the complete
retirement outcome; neither is replaced with a generic metadata error.
Mojo process aborts are not caught as recoverable panics. Rust panic diagnostics
translate only where the existing native/runtime boundary can actually expose a
recoverable defect.

`HttpResponseMemoryCapacity` and `HttpResponseMemory` group startup-provisioned
response controls, body/header inventories and read/cancellation authority. The
capacity dimensions distinguish live responses, concurrent reads per response,
drain listeners and cancellation listeners. Concrete preparation APIs select
physical memory explicitly; sharing a descriptor does not multiply capacity.
Response and listener counts are nonnegative; the per-response concurrent-read
count must be positive. Invalid ranges and arithmetic overflow remain checked
memory failures.
`HttpResponseMemory.prepare(plan, capacity, headers, panics, utf8, bodies)` retains
the separately provisioned header, panic, UTF-8 diagnostic and body descriptors
and prepares response read/lifetime authority before the plan is sealed.
`storage_bytes(capacity)` accounts for those new response controls; the selected
dependency inventories require their own budgets. The example's
`prepare_responses` preserves that separation.
Escaped response/body/header handles retain occupied storage until their actual
owners return it. Arbitrary application pointees and native provider internals
keep their existing allocation domains.

## Body read and close

`HttpBody` provides a concrete owned Read operation and an already-admitted
Close operation. `read` receives the exact admitted `HttpBodyStorage` destination;
`abort` returns an outcome so provider abort defects retain cleanup custody.
`OwnedHttpBody.new` pairs the actual body with its close operation;
`from_regional` retains a caller-selected shared body cell through
`RegionalHttpBody`, preserving the concrete provider type without a vtable-layout
assumption.
Every response read admits body quota and its abort-cleanup authority before
calling the native read factory. The factory starts only on first poll. The
response admits no more than its configured concurrent read count, even when
the shared body pool has spare cells. Native completion must return the same
admitted destination identity.

Physical body quota refusal remains a `MemoryError`. A stopped response reports
a provider failure rather than dispatching another native read.
`HttpBodyBytes` owns immutable bytes. UTF-8 text conversion uses the standard
validator; `HttpBodyText` retains the same payload backing, while an invalid
encoding retains original body ownership and the typed diagnostic in
`TextFailure`. `try_clone()` shares payload ownership rather than copying it;
`try_bytes()` retains a text body's original byte owner.
Completing native read work returns its response-read permit independently of
the immutable body's payload ownership. Retaining a byte/text alias can keep a
body-pool cell occupied after response close has drained native reads.

Close stops read admission and publishes lifetime cancellation, then calls
native abort outside the metadata gate. It waits for read permits to retire
before polling its already-admitted native close under a cancellation mask.
Read-abort, close-abort and native-close failures keep their cleanup ordering and
custody. An unfinished close dropped while the caller still owns a read parks
close authority in response state instead of synchronously waiting on that same
caller. The final response owner settles native close before releasing backing.

Synchronous retirement consumes a standard-runtime raising task and suspends
between pending polls. The operation, cancellation context and body owners stay
retained until the actual native wait returns. Runtime coroutine frames and
upstream dependency allocations retain their existing allocation boundary;
these modules do not establish whole-program R accounting. A noncooperative
native operation can prevent settlement.

## Effect operations and scopes

The Effect-facing family acquires responses using selected `EffectConstruction`
and `HttpResponseContext`, applies the caller's status predicate, translates
`FetchFailure`, reads bounded UTF-8 text, and retires response ownership through
scopes. `request` exposes a scoped response; `text` reads that response;
`with_response` gives a response to a caller body while retaining lexical cleanup;
`fetch_text` combines acquisition, status acceptance, text decoding and close.

`HttpResponseContext[E](cleanup, response_failures, memory)` is an owning Mojo configuration with
checked `try_clone()`, adapting Rust's borrowed grouping of response resources.
Its `PreparedCleanupConfig[E]` reserves application-domain rejection cleanup;
its independent `PreparedCleanupConfig[Defect]` reserves native response
retirement, and `HttpResponseMemory` supplies response controls and read quotas.
Native retirement does not borrow the application E ledger or depend on the
transport's phantom response marker. The example's `response_context` retains
all three explicitly selected descriptors.
`http_request[E, R, Mapper](construction, response, request, on_error)` returns
`Effect[HttpResponse[R.Transport.Body, R.Transport.Error], E, R]`, with
`R: HasMemory & HasHttpTransport`. The native response marker and application E
are independent; selecting a transport does not constrain them to be equal.
The raw acquisition result is caller-owned. `request` attaches it to an explicit
scope, while lexical use/fetch retain close ownership through their body.
`text[Body, E, R, Mapper](construction, scoped_response, on_error)` accepts a
`ResourceValue[HttpResponse[Body, NativeE]]` (inferring NativeE) and returns
`Effect[HttpBodyText, E, R]`.

`FetchFailure` distinguishes Memory, Transport, Http and Decode. Memory carries
exact physical facts; Http carries the provider status; Transport/Decode carry
the original defect. The error mapper consumes a failure into application E.
Generic recipe, frame and output admission remains under
`EffectConstruction`'s selected capacity policy. A failure mapper is not a
promise to intercept every enclosing Effect reservation. Native cancellation,
defects and compound cleanup retain structured failure semantics.

Status rejection and failed response use still retire the actual response.
Scope-close publication must wait for admitted reads, abort and close to settle.
The high-level family uses the existing scoped execution and resource lifetime
machinery rather than introducing a separate lifetime framework.
`PreparedScopedExecution[E]` retains the selected `PreparedScopePool[E]` and
independent interpreter `RunFrames`. `try_new` and `try_clone` retain those
actual authorities fallibly. Lexical response-use/fetch operations take this
prepared execution descriptor, rather than inferring physical scope or frame
capacity from an integer or an unrelated execution region.
The example's `prepare_execution` prepares actual scope rows and segments,
attaches selected cleanup and panic inventories, and retains caller-provided
run frames. Its numerical bounds are example choices; callback storage,
interpreter frames and diagnostic pools remain independently funded.
Prepared scope checkout rejects callback storage aliased with the cleanup
configuration's frame backing (`ControlPoolAlias`); run frames likewise keep
work and cleanup backing distinct. This HTTP usage does not claim completion
of the broader prepared-scope checkpoint or detached-segment API family.

The scoped public calls take `(construction, response_context, scope,
request_value, accept_status, on_error)` for `request`, and
`(construction, response_context, execution, request_value, accept_status,
on_error[, use_response])` for `fetch_text`/`with_response`. Status and error
callbacks are owned captures. The use callback consumes its
`ResourceValue[HttpResponse[Body, NativeE]]` and returns the caller's
`Effect[A, E, R]`. Caller R must provide `HasMemory & HasHttpTransport` and be
owned for accepted work; `text` needs `HasMemory` without selecting another
transport.

## Source and verification

| Rust responsibility | Mojo source |
| --- | --- |
| Owned request fields, methods, options and status | [request.mojo](../effect/http/request.mojo) |
| Transactional header builders and immutable tables | [headers.mojo](../effect/http/headers.mojo) |
| Bounded body storage, immutable bytes and UTF-8 text | [body.mojo](../effect/http/body.mojo) |
| Cold preadmitted native operation and selected transport trait | [transport.mojo](../effect/http/transport.mojo) |
| Response construction and rejected acquired-body retirement | [construction.mojo](../effect/http/construction.mojo) |
| Read admission, response ownership and exact destination checks | [response.mojo](../effect/http/response.mojo) |
| Prepared response inventory, read-driver permits and cancellation/drain authority | [memory.mojo](../effect/http/memory.mojo) |
| Stop/drain/abort/masked close and final-owner settlement | [lifecycle.mojo](../effect/http/lifecycle.mojo) |
| Scoped request, lexical response use and fetch-text composition | [scoped.mojo](../effect/http/scoped.mojo) |
| Caller-selected scope rows and independent interpreter frames | [prepared.mojo](../effect/scope/prepared.mojo), [execution.mojo](../effect/scope/execution.mojo) |

Compile-only checking is required. Tests, examples, harnesses and produced
binaries must not execute while the whole-plan execution gate remains closed.
The workflow import and two concrete consumers compiled successfully with the
package environment. One checks the selected provider's send/poll capability.
The other checks request-memory construction; response-memory and context
construction; prepared scope rows/segments, cleanup/panic configuration and run
frames; all five HTTP Effect operations; native response read/close; and
prepared response reservation. It uses the example's concrete provider and
Application with `Int` application errors and native marker. It does not cover
every provider/type combination or qualify runtime behavior.

Commands used `pixi run --manifest-path mpkgs/effect/pixi.toml mojo build` with
`-I mpkgs/effect -I mpkgs/effect/examples`. No binary was executed. The exact
task temporary consumers and outputs were removed after recording results;
the maintained workflow source remains in `examples/`.
