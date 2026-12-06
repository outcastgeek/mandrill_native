# Watch through R

Implement `HasWatch` to select a `WatchReceiver[Item]` and execution memory from
the running environment. `changed_effect` waits for an unseen version or sender
closure. Updates coalesce to the latest version; an unseen final version is
reported before closure. `borrow_and_update_effect` retains that version as an
owned `WatchView` and advances the same receiver cursor after retention succeeds.

The Effect retains the selected receiver's existing listener with counted
ownership. It allocates no second listener and stores no borrowed R pointer.
Cursor access stays under the state gate. Cancelling an operation drops only its
aliases, preserving R's receiver and seen cursor for another run. The ordinary
`WatchReceiver.try_clone` still admits an independent listener with its own cursor.

Closure remains expected `WatchError.Closed`; memory refusal, interruption and
driver loss remain structured runtime reasons until the terminal policy.
Publication/snapshot retirement happens outside the state gate. Native wake
registration is still absent from Watch; these operations use existing admitted
cooperative polling.

The focused `tests/watch/effect_bridge.mojo` checks cursor reuse, coalescing,
interruption without cancelling the parent, receiver survival, retained latest
views and complete record retirement. `tests/watch/runtime.mojo` separately
checks independent listener admission and final-update-before-closure behavior.
