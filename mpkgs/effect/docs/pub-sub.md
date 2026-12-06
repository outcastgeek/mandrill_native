# PubSub subscriptions and scoped feeds

`PubSub[T]` retains one broadcast hub. `new(options,memory)` uses explicit
selected backing; `new_with_memory(construction)` uses the existing prepared
construction bank. `make[R](construction,options)` returns a cold Effect that
creates a fresh hub from the executing R's selected work memory. Logical
subscriber-buffer capacity and overflow/replay policy remain separate from
physical payload, subscriber, publication and listener capacities.

Ordinary handle methods accept `EffectConstruction[PubSubError,R]`. Recipes
retain that same hub; they do not select another provider from R:

| Method | Result and ownership |
| --- | --- |
| `publish(construction,value^)` | Own one candidate; claim it after publication admission. Reuse reports expected PublishValueConsumed. |
| `publish_with(construction,factory^)` | Retain a reusable owned factory and produce a fresh T after admission for each started execution. |
| `subscribe(construction)` | Register a fresh owned `Subscription[T]` each execution. Registration and replay use the same publication gate. |
| `subscribe_with_storage(construction,subscriptions)` | Use the selected bound subscription bank; an unrelated hub is rejected. |
| `publish_with_storage(construction,publication,value^)` | Admit the bound publication row and payload before claiming the candidate. |
| `publish_factory_with_storage(construction,publication,factory^)` | Check hub identity and admit actual work storage before calling the factory. |
| `shutdown(construction,mode)` | Close the retained hub; first shutdown policy wins, and later calls return false. |
| `shutdown_with_storage(construction,cleanup,mode)` | Admit a selected shutdown row before committing closure; preserve an actual storage error. |

Bind `PubSubSubscriptionMemory`, `PubSubPublicationMemory` or
`PubSubShutdownMemory` to the same canonical hub to obtain the corresponding
storage handle. Those banks have independent capacities and remain the source
of admission for their bound operations. A bound handle for a different hub
cannot publish or close this hub. Recipe storage and the application failure
policy do not replace those physical banks.

`Subscription.take(construction)` returns one `SubscriptionEvent[T]`: an Item
owning a `PayloadView[T]`, a Lagged count, or End. `pull_chunk(construction)`
converts Item to an inline one-element `Chunk`, End to stream End, and Lagged to
an expected `PubSubError.lagged` carrying its missed count. It never silently
skips a loss notification. `take_with_storage` and `pull_chunk_with_storage`
select the same implementation with the supplied descriptor.

A payload view retains the actual shared payload cell, so it can outlive the
subscription or reader. It exposes an immutable T borrow without requiring T
to be Copyable. Physical payload capacity remains charged until the last view,
replay/current owner and subscriber owner release it.

`Subscription.close_now()` and the cold `unsubscribe(construction)` remove the
registration; repeated close returns false. Dropping the Subscription closes it
even if an already constructed read recipe still retains its metadata owner.
Pending reads continue through the existing prepared subscription engine and
observe its terminal channel.

`subscribe_scoped(hub,scope,construction,cleanup?,subscriptions?)` returns
`Effect[ResourceValue[Subscription[T]],PubSubError,R]`. The existing scope engine
admits resource/release custody before executing subscription acquisition.
Release calls the canonical close path under the scope's protected settlement.
Optional cleanup and bound subscription storage reuse the existing prepared
scope and PubSub capabilities. The same entry is available as the PubSub
`subscribe_scoped` extension method.

`stream(hub,construction,cleanup?,subscriptions?)` returns a cold
`Stream[PayloadView[T],PubSubError,R]`. Each scoped open acquires its own
subscription. Its reader checks the invalidatable resource handle before
building a pull; an ended scope reports `ResourceScopeEnded`. Early reader
close and scope release share the same idempotent subscription close path.
The Stream uses the existing `EffectStreamReader` and scope engine, including
normal cleanup settlement; it does not install a scheduler or another fanout
implementation. The `PubSub.stream` extension method selects the same factory.

Implement `HasPubSub` when one reusable program should resolve a hub from each
execution's R. `pub_sub()` returns `PubSub[Item]` and `memory()` supplies its
default invocation memory. `subscribe_effect`, thin-factory `publish_effect`
and `shutdown_effect` select that hub at execution and compose the ordinary
operations. Owned reusable publication factories remain available through the
ordinary handle methods.

Drain shutdown lets existing subscriber buffers be read before End; Discard
retires buffered ownership. Both reject new publication and subscription work.
Expected PubSub failures, including Memory and PublishValueConsumed, remain
expected errors. Interruption and driver loss keep their runtime channels until
the runner policy. Nonraising Mojo factories do not claim Rust panic-unwind or
process-abort recovery.

The [feed example](../examples/pub_sub_feed.mojo) opens one scoped subscription,
publishes two revisions through R, drains the hub, reads both revisions and End,
then closes the scope through its existing Effect adapter. This example and the
new adapters are source only pending parent compiler integration. Runtime
execution remains controlled by the whole-goal gate.
