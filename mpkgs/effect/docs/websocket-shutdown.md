# Scoped WebSocket shutdown

The scoped WebSocket path adopts an `OwnedWebSocket[S]` into a
`WebSocketConnection[S]`. The provider supplies both the exact socket owner and
an already admitted, lazy `S.Dispose` operation. `Dispose.A` is `NoneType` and
`Dispose.E` is `Defect`. The provider must reserve disposal before opening the
native socket; an accepted socket cannot require a later fallible allocation to
obtain its disposal operation. `abort` must make accepted I/O settle. Dropping
an I/O operation is not a substitute for disposal.

This document describes implementation source, not demonstrated runtime
behavior. The Rust reference inspected is `crates/effect/src/websocket.rs` and
`websocket/owner.rs` at checkout `41818eeb0383b601f06a63f1ebec79febf1f88c9`.
Rust's `WebSocketConnection::release` claims its drain and disposal operations,
aborts, closes admission, awaits accepted I/O, then awaits disposal. It appends
abort and disposal failures in that order.

## Admission and acquisition

`with_socket_map_error` reserves the cleanup ledger and retains its error mapper
before invoking acquisition. `own_socket` uses the core adoption operation to
reserve a `SocketReservation[S]` before the acquisition recipe runs. That
reservation includes the connection frame, reset controls, accepted-operation
drain, and independent shutdown worker storage. Exhaustion at this stage keeps
the acquisition body cold and follows the construction capacity policy.

The shutdown state, native Task handle storage, payload, completion latch and
wake records use the selected prepared memory. The concrete shutdown layout
must fit that storage; reservation is physical, not a concurrency counter.
Preparation can fail before acceptance. Unused shutdown reservations join their
prepared worker without waiting for an operation gate that was never closed.

On success, `WebSocketConnection.new` transfers the socket and binds disposal
into its reserved shutdown state without another capacity request. Negotiation
validation happens under scoped ownership, so invalid protocol selection still
releases the accepted socket. The adoption operation protects terminal success
until this handoff, including acquisition settlement after driver loss. It does
not authorize remaining business continuations after loss.

The Rust raw `OwnedWebSocket` has no standalone disposal `Drop` implementation.
This scoped handoff does not introduce a separate raw-owner Drop protocol.

## Shutdown ownership

The connection's `_Inner` owns the socket, controls and `_Shutdown`. The worker
owns an independent `_ShutdownState[S]` containing the drain, disposal and
completion report. It does not retain `_Inner`; there is no
`_Inner -> Task -> _Inner` ownership cycle. Once bound, disposal remains in its
R-owned state slot through polling and terminal settlement.

The release path claims shutdown under the connection gate before touching the
native socket. A duplicate claim reports `ResourceReleasedTwice`. On its first
poll, release then captures the caller's cleanup context before starting the
worker. The worker adopts its trace, work and cleanup authorities once while
retaining the worker's own admitted native wake. The winning claim marks the
connection ended, closes send/receive gates, calls abort, closes
the close gate and stops operation admission. The worker waits until every
accepted operation driver has retired, then polls disposal with interruption
masked. Abort failure does not skip the drain or disposal.

Cleanup-context capture can refuse with `MemoryError` after the sole claim. In
that case release retains a typed `Refusal` as its primary failure and still
aborts, stops admission and starts the preadmitted worker with its fresh
protected fallback context. It joins before publishing the refusal; any abort
and disposal failures remain ordered secondary cleanup failures. Driver loss
before the first release poll and raw final-owner destruction also use that
fresh protected context.

`WebSocketRelease.poll` awaits the completion latch. Its driver-loss settlement
joins the same standard Task worker. Final `_Inner` destruction also begins and
joins that worker while the socket and control authorities remain alive. A cold
release value dropped while another connection owner survives leaves custody
with that owner; final connection destruction remains responsible for shutdown.
Once shutdown has started, its independent worker retains disposal custody. A
raw active release value can be dropped while a connection alias keeps `_Inner`
alive; the worker continues independently. Explicit release polling and
driver-loss settlement join before returning their outcome, and the final
connection owner joins before its fields are destroyed. Omitting a blocking
release destructor is an implementation decision, not a separate user
requirement.

## Failure custody and limits

Normal release consumes the reserved cleanup ledger and mapper. Abort failure
is mapped as `WebSocketError.Transport(Abort, cause)`; disposal failure is mapped
as `WebSocketError.Transport(Dispose, cause)`. They are appended in that order.
The enclosing scoped machinery retains the body's primary outcome and combines
release failures with it. Driver loss still settles native ownership before
delivering its typed failure. A final destructor can join shutdown but has no
caller outcome channel in which to publish cleanup failures.

The worker reuses `runtime/service_driver.mojo` and the standard Task runtime.
R-backed Task handle storage does not establish that compiler coroutine frames
or AsyncRT's internal allocations use R. Native `ArcPointer` ownership and
message byte allocation findings also remain separate R3 obligations. This
shutdown work does not close those findings or establish full T13 compliance.
Runtime execution, fault injection and SDK qualification remain deferred under
the whole-plan execution gate.
