# Prepared oneshot channels

This module implements the current `prepared_oneshot.rs` channel contract.
`PreparedOneshotPool[T].prepare(memory, capacity)` provisions channel state,
receiver listeners and pool inventory inside one actual allocation funded by
the supplied R memory. `storage_bytes(capacity, alignment)` reports its complete
nested-plan request, including native region metadata and padding. The supplying
memory's cell geometry determines its actual occupied charge. Capacity may be
zero. An overload accepts explicit typed state/listener regions and controls
for applications already laying out their own `MemoryPlan`.

`prepared_oneshot[T](memory)` provisions one channel and returns its unique
`PreparedSender[T]` and `PreparedReceiver[T]`. The matching
`prepared_oneshot_storage_bytes[T]()` planner uses the same physical layout.
No global allocator or application executor is selected by these constructors.

The pool's `try_clone()` retains its existing inventory; `try_channel()` admits
both endpoints and their real listener before publishing them. Physical
exhaustion or owner-retention refusal returns `MemoryError` and releases partial
admission. Pool retirement preserves live endpoints. The state cell returns
only after both endpoints retire, so a retained receiver cannot observe a later
channel generation.

`sender.send(value)` consumes the sender and returns an `Outcome` containing
either success or the original unaccepted T. `send_if(value, predicate)` tests
eligibility under the channel's publication gate, only while reception remains
live. Its nonraising predicate must not enter or retire this same channel.
Values need not be copyable. Payload types must have owned capture evidence;
ordinary borrowed spans are rejected at the public preparation call.

`receiver.poll()` reports pending or transfers a complete value/closed outcome.
Dropping the sender wakes an uncompleted receiver with `PreparedOneshotClosed`.
`receiver.retire()` consumes reception and returns any value already delivered;
a concurrent sender either delivered that value or receives it back. Payload
destruction happens outside the publication gate.

The receiver also supports native `__await`. It borrows the same unique
endpoint and uses its already provisioned listener, with a ready check under
the publication gate to avoid missed notifications. Notification is queued
through stock AsyncRT after unlocking. Keep the receiver alive and join or
await the linear native task before retiring it. Receiving a value keeps the
endpoint/listener alive until the receiver itself retires.

For the Effect driver, `receiver.receive_operation()` consumes the receiver
into a `PendingOperation`. Its zero-cleanup-bound failure distinguishes expected
sender closure, interruption, physical wake-registration refusal and typed
driver loss. Cancellation retires only that receiver; it does not publish a
payload. The normal Effect driver can register native readiness on the same
listener.

Run `test-oneshot` through the Effect manifest. The complete consumer is
[run.mojo](../tests/oneshot/run.mojo): move-only transfer and exact destruction,
predicate rejection, receiver retirement, listener exhaustion/reuse, retained
endpoints after pool retirement, exact layout, Effect wake/cancellation, and
native delivery/closure/already-ready cases. External compiler consumers pair
owned payload acceptance with borrowed payload rejection.
