# WebSocket capability and ownership

WebSocket exposes application-selected native socket and transport capabilities,
owned frames/messages, bounded message assembly and scoped connection lifetime.
The contracts follow current [websocket.rs](../../../crates/effect/src/websocket.rs),
[metadata.rs](../../../crates/effect/src/websocket/metadata.rs) and
[owner.rs](../../../crates/effect/src/websocket/owner.rs). A provider owns its
reactor and protocol implementation; the library does not install a global
client. The [native workflow source](../examples/websocket_workflow.mojo) uses a
concrete polling mock without opening sockets or adding a protocol/TLS stack.

Current source must compile. Runtime behavior remains unverified while the
whole-plan execution gate is closed.

## Values, metadata and negotiation

`WebSocketMessage` distinguishes immutable UTF-8 Text and Binary payloads.
Payload cloning retains actual storage fallibly; it does not require copying
application bytes. Regional owners remain valid after connection retirement,
and the final owner clears its cell before reuse. Rust's native-byte conversion
paths distinguish transferable storage from owners requiring retained adaptation;
the native Mojo example selects explicit regional ownership.
Mojo's `WebSocketNativeBytes` retains transferred native List/String storage.
`try_into_native_bytes()` transfers supported exact-capacity owned storage;
otherwise it raises the unchanged original owner. Raw owned/transport payloads
that cannot yet share a control refuse `try_clone()` with
`MissingRuntimeStorage`; `admit(frames)` selects a retained R-funded control
before reusable sends. Admitting that control does not relocate an existing
native payload into a different allocation domain. Regional and already-shared
owners keep their actual backing throughout adaptation.

`WebSocketMetadataCapacity` separates URI count/byte width, offered-protocol set
count, protocols per set, protocol byte width, and close-description count/width.
`WebSocketMetadataMemory` prepares those actual inventories. URI and protocol
construction checks admission and complete UTF-8 lengths before publication.
Protocol sets preserve order, duplicates and exact case. No additional URI,
nonblank or protocol-token validation is implied by these containers.

`WebSocketProtocols.select(value)` consumes a preheld offered set into a checked
negotiated view without admitting another owner after native acquisition.
`select_index` checks immutable logical length. `WebSocketProtocolError.Unoffered`
reports an absent value or out-of-range index. The selected view retains the
complete immutable set that owns its bytes.

`WebSocketTextStorage` reserves a close-description slot before native receive.
`finish(value)` publishes complete text into that slot. The token is separate
from Optional: an absent close description differs from a present empty string.
`WebSocketCloseInfo` owns optional numeric status and optional description.

`WebSocketConnectOptions` owns URI, HTTP headers, ordered offered protocols and
explicit `WebSocketLimits`: positive maximum assembled message bytes, positive
native receive-buffer bytes, and a close timeout. Cloning options retains the
actual metadata/header owners. `OwnedWebSocket.negotiate` checks the selected
peer protocol against offered protocols; no selected protocol is also valid.
A provider reporting a selected string without negotiation remains Unoffered,
rather than silently accepting an unvalidated peer choice.

## Native provider contract

`WebSocket` selects owned Send, Receive, Close and Dispose operation types.
Send/Close/Dispose succeed with `NoneType` and report native `Defect`; Receive
returns `WebSocketFrame` or `WebSocketTransportError`. Each operation receives
selected transport-frame memory and cancellation context. Admission can refuse
with `MemoryError` before accepting native work. Receive additionally takes the
positive receive-buffer bound and its preheld close-description token.
`close` has no extra code/reason argument in the current capability contract.
`subprotocol` borrows the provider's optional selected string.

`abort` must cause accepted native I/O to settle. Dispose joins native ownership;
dropping a future is not a substitute for disposal. Providers reserve a concrete
`PreparedTransportFuture` before acquiring native ownership, then bind the
actual input without further allocation or factory invocation. Runtime-owned
factory captures use the existing consuming `TransportFactory` role. Native
operation and context owners stay retained through actual settlement.

`OwnedWebSocket` pairs its socket owner with an already-admitted disposal
operation. `from_regional` transfers a caller-selected shared socket cell without
admitting another alias after acquisition. Concrete socket types retain their
native dispatch contract; Rust vtable layout is not reproduced or serialized.
`WebSocketTransport` selects its concrete Socket and owned Connect operation;
Connect returns that `OwnedWebSocket` or a native defect. `HasWebSocketTransport`
selects the provider through caller R.

## Prepared connection memory

`WebSocketMemoryCapacity` separates these physical inventories:

| Field | Authority |
| --- | --- |
| `connections` | Simultaneously live connection owners |
| `operations` | Concurrent accepted operation admission per connection |
| `send_waiters` | Waiting serialized send operations |
| `receive_waiters` | Waiting serialized receive operations |
| `close_waiters` | Waiting serialized close handshakes |
| `drain_listeners` | Observers waiting for accepted operations to settle |
| `retained_messages` | Message cells, including escaped immutable payloads |
| `message_bytes` | Physical bytes per retained message cell |

Send, receive and close have separate one-at-a-time FIFO protocol gates. Their
waiting bounds are independent of accepted-operation capacity. Message payloads
are independently retained: removing connection ownership does not reclaim a
cell still held by an external message alias.

`WebSocketMemory` prepares connection owners, gates, provider admission/drain
controls and message backing. It retains separately selected transport recipes,
cleanup configuration and metadata. `transport_frames()` retains precisely the
selected native-operation frame memory. Connection acquisition rejects a logical
message limit exceeding its physical message-cell width before exposing the
connection. Sizing and preparation preserve arithmetic/layout and physical
reservation failures. Native provider internals and arbitrary application
pointees retain their existing allocation domains.
The concrete Mojo descriptor is `WebSocketMemory[Socket]`;
`prepare(plan, capacity, recipes, socket_cleanup, metadata)` takes
`socket_cleanup: PreparedCleanupConfig[WebSocketError]`. That socket-domain
ledger remains distinct from an application E cleanup ledger in mapped scoped
operations. All counts other than positive `operations` are nonnegative; logical
message/receive limits themselves must be positive.

## Connection operations

`WebSocketConnection.try_clone()` retains the connection owner. `subprotocol()`
borrows its validated negotiated view. Connection send/receive/abort/close return
Effects in caller R and report `WebSocketError`; recipe and native-operation
admission remain checked before provider work.
In Mojo the type is `WebSocketConnection[Socket]`. `send[R](message^)`,
`receive[R]()` and `abort[R]()` require `R: HasMemory` and return success types
`NoneType`, `WebSocketReceive` and `NoneType`, respectively. `close[R]()` returns
`NoneType` with the sleeping-clock constraint described below. Their recipes use
the connection's selected construction memory; no new transport is selected by
those operations.

Send admits reusable payload ownership, checks the maximum message size, obtains
operation admission and the send gate, then invokes native send. Completed
Text and Binary messages keep their original immutable owners through accepted
native work. An oversized message reports `MessageTooLarge` before dispatch.

Receive obtains operation admission, an assembly cell and the receive gate.
Each native frame receive reserves its close-description authority first.
A Data frame identifies Text, Binary or Continuation, owned bytes, and whether
it ends the message. Assembly rejects continuation before a start, a new start
before the prior message ends and invalid final UTF-8.
Both logical maximum and physical buffer bounds remain enforced. Successful
assembly returns `WebSocketReceive.Message`; a Close frame returns
`WebSocketReceive.Closed` with its owned status/description, preserving a
present-empty description.

`abort` is an uninterruptible request to end the connection, close send/receive
gates and invoke native abort. It preserves an Abort-phase native defect.
Graceful `close` uses caller R's clock and explicit timeout while serializing
close handshakes. After native close/timer admission it marks the connection
ended and closes send admission. A timeout aborts native work and still joins
the accepted close; abort and late close failures follow the timeout/interruption
primary in cleanup order. Successful graceful close does not replace disposal.
Mojo close requires `R: HasMemory & HasClock` with `R.ClockType: SleepingClock`.
The example supplies the selected `PreparedSleepClock` adapter, translating
Rust's combined clock contract without replacing timer settlement with
elapsed-time polling. Its typed owned sleep operation preserves interruption,
overflow and native clock defects; admission remains fallible.

Scoped retirement aborts, closes the close gate, stops operation admission,
awaits accepted-operation drain, then polls the already-admitted disposal.
Abort and Dispose failures remain in the prepared cleanup ledger, in that order.
Disposal and the connection's native owner cannot be released before accepted
I/O has settled. A noncooperative provider can prevent settlement.

## Scoped facades and application errors

`with_socket` acquires an owned socket Effect and gives the body a scoped
`ResourceValue[WebSocketConnection]`. `with_connection` obtains its socket through
R's selected transport and the owned connect options. Both accept explicit
construction, cleanup, connection memory and `PreparedScopedExecution` authority.
The connection validates negotiated protocol after acquiring retirement
ownership, so negotiation refusal still disposes the actual native socket.

The `_map_error` forms translate `WebSocketError` into independently selected
application E. `WebSocketResources` groups the caller-selected construction,
cleanup, connection-memory and scoped-execution descriptors. A mapper consumes
its source error; generic outer Effect admission retains the construction
capacity policy rather than promising that every refusal reaches this mapper.
Bodies return the caller's Effect and retain normal scoped cleanup semantics.

The concrete Mojo construction surfaces are:

| Call | Owned inputs and result |
| --- | --- |
| `connect[E, R, Mapper](storage, options^, mapper^)` | Raw `Effect[OwnedWebSocket[R.Transport.Socket], E, R]` |
| `own_socket[Socket, E, R](storage, memory, acquire^, limits)` | Admits connection backing before observing raw acquisition; `Effect[WebSocketConnection[Socket], E, R]` |
| `with_socket[A, R, Use](storage, cleanup, memory, execution, limits, acquire^, use^)` | Fixed `WebSocketError` acquisition/body; `Effect[A, WebSocketError, R]` |
| `with_connection[A, R, Use](storage, cleanup, memory, execution, options^, use^)` | Transport-selected acquisition and the same fixed-error result |
| `with_socket_map_error[A, E, R, Mapper, Use](resources, limits, acquire^, mapper^, use^)` | Independently mapped acquisition/body/retirement; `Effect[A, E, R]` |
| `with_connection_map_error[A, E, R, Mapper, Use](storage, cleanup, memory, execution, options^, mapper^, use^)` | Transport-selected mapped acquisition/body/retirement |

The socket type is inferred for `with_socket` and `with_socket_map_error`.
`R` supplies `HasMemory`; connection acquisition additionally requires
`HasWebSocketTransport`. The mapper consumes `WebSocketError`; the use callback
consumes `ResourceValue[WebSocketConnection[Socket]]` and returns the caller's
Effect. `WebSocketResources[E, R, Socket]` owns and fallibly clones the selected
descriptors, adapting Rust's borrowed resources grouping. Options are moved
into a reusable recipe capture; per-run retention is checked before native work.
Raw adoption retains the negotiation outcome; the scoped facades perform its
validation after protected ownership has been established. `check_protocol()`
exposes the retained connection's negotiation outcome to low-level adapters.

`WebSocketError` distinguishes Memory, Closed, InvalidProtocol,
MessageTooLarge, InvalidMessage, Transport and CloseTimeout. Transport failures
retain both original defect and Connect/Send/Receive/Close/Abort/Dispose phase.
Cancellation remains structured interruption when the operation is interruptible;
cleanup custody and masking follow the existing execution engine.
`FragmentAfterClose` is a declared invalid-message variant in current Rust;
its declaration alone does not add an extra transition rule to the receive path.

## Source and compilation status

| Current Rust responsibility | Mojo source |
| --- | --- |
| Byte/text owners, native conversion, messages, frames, receive events and options | [values.mojo](../effect/websocket/values.mojo) |
| Typed memory/protocol/message/lifecycle errors and operation phases | [errors.mojo](../effect/websocket/errors.mojo) |
| Retained URI/protocol/description pools and negotiated views | [metadata.mojo](../effect/websocket/metadata.mojo) |
| Native socket/transport traits and associated operation channels | [transport.mojo](../effect/websocket/transport.mojo) |
| Exact native/regional socket ownership and preadmitted disposal | [owner.mojo](../effect/websocket/owner.mojo) |
| Connection controls, FIFO gates, operation quota and message storage | [memory.mojo](../effect/websocket/memory.mojo) |
| Send, frame assembly, receive, protocol view and public operation recipes | [connection.mojo](../effect/websocket/connection.mojo) |
| Abort, clock/native-close race, joined timeout and disposal retirement | [lifecycle.mojo](../effect/websocket/lifecycle.mojo) |
| Raw connect, guarded native adoption and all four scoped facades | [construction.mojo](../effect/websocket/construction.mojo) |

Compile-only consumers passed for the workflow import, concrete native provider,
regional payload and metadata preparation, raw connect/adoption, all four scoped
facades, send/receive/abort/close and protocol views. The concrete scope includes
the example's socket, caller-selected `Application`, `PreparedSleepClock`, fixed
`WebSocketError` and mapped `Int` error channels. The full workflow build emitted
an existing unused-assignment warning in `memory/cleanup.mojo`; the import and
provider builds emitted no diagnostics.

These builds do not establish runtime behavior. No tests, examples, harnesses or
produced binaries were executed; execution remains deferred while the global
gate is closed. The exact temporary consumer sources and outputs were removed
after recording these results; this documentation and workflow source remain.
