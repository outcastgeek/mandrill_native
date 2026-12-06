This first stream/sink slice translates current Rust revision
`52fa8be5b85cfe2503bdc3c734b0775d76e68260`, principally
`stream/prepared.rs`, `sink/prepared.rs` and `tests/stream_inline.rs`.

`PreparedStreamPull` owns its selected service handles and mutable source state.
`poll_next` returns pending, an owned singleton, end, or a full unclassified
failure reason. `poll_close` may also suspend and must settle accepted work.
Factories select and retain their handles through the invocation's R; the
pending source never stores an unsafe pointer to borrowed R.

`StreamAdmission` reserves the actual source layout and a cleanup record before
calling its factory. A refused direct pull leaves the source available for a
retry. Consuming collect/fold failures instead start protected source close.
Close polls are masked, and `scope.finish_cleanup` retains the original primary
and later close failures without classification or new allocation.

`collect_stream` obtains one fixed `Array[Optional[A],capacity]` output backing
before upstream callbacks. It detects overflow after obtaining the item that
exceeds the bound, retires all owned items and closes upstream. The matching
`take_stream` stops at the bound without over-pulling; take-zero starts no source.
Both are cold `Effect[StreamBatch[A,capacity],E,R]` descriptions. A returned batch
owns its actual backing after the source retires. Borrowed inspection cannot
escape its input; `pop_front` transfers ownership once and unread items retire
when the batch is dropped.

`fold_stream` reserves accumulator, source and cleanup storage before either
initializer or source factory. Each step receives mutable accumulator state and
one owned item, returning full `Exit[Bool,E]`: True continues; False requests
close. Step failure and cancellation keep source retirement ahead of terminal
publication. `FoldValue[S]` retains the original physical accumulator slot;
`with_value` borrows it and `into_value` moves S out while releasing that slot.

Stream retirement now uses a standard-library task prepared before the source
factory accepts work. Dropping a source, collect, or fold owner activates and
joins that same task; it creates no replacement task during destruction. The
source and cleanup record survive the join, and abandonment destructors keep
their output or accumulator until source retirement finishes. Explicit close
uses the caller's masked context; the native worker uses its separately admitted
context. See [stream retirement](../../docs/stream-retirement.md) for the exact
ownership, context and native-allocation boundaries.

The implementation and fixtures in the current retirement pass are source and
compile-only work. Runtime execution remains deferred by the whole-plan gate in
`plan.md`; the previously recorded executions below describe earlier revisions
and do not qualify the replacement retirement path.

Canonical packaged verification, from the repository root:

```sh
mkdir -p /tmp/mandrill-effect-stream
pixi run --manifest-path mpkgs/effect/pixi.toml mojo precompile mpkgs/effect/effect -o /tmp/mandrill-effect-stream/effect.mojoc
pixi run --manifest-path mpkgs/effect/pixi.toml mojo -I /tmp/mandrill-effect-stream -I mpkgs/effect/tests/stream mpkgs/effect/tests/stream/run.mojo
```

That command exited zero without warnings on pinned Mojo
`1.3.0.dev2026120405`. The canonical target invokes these fixture mains:

| Fixture | Runtime evidence |
| --- | --- |
| `runtime.mojo` | Cold creation, ordered move-only items with separate actual leases, source retires before output, unread items drop exactly once |
| `bounds.mojo` | Zero/one/overflow matrix, cold abandonment, take-zero and take-two without an extra pull |
| `refusal.mojo` | Occupied startup backing skips factory, release/retry; held payload exhausts a direct source and retry resumes unchanged |
| `fold.mojo` | Ordered fold result 246, early stop after two items, move-only accumulator retained in its original slot |
| `fold_refusal.mojo` | Physical refusal precedes initializer, retry, expected step error 13 retires accumulator/upstream |
| `cancellation.mojo` | Pre-start cancel skips factory; suspended item survives cancellation; observer/classifier stay pending while close is held; interruption/expected 7 and cleanup 9 preserved; early-take item survives delayed close and source retirement |

The compiler borrow pair remains separate probes because it imports the shared
fixture source module. Run with the same two import paths above:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml mojo build -I /tmp/mandrill-effect-stream -I mpkgs/effect/tests/stream mpkgs/effect/tests/stream/negative/borrow_batch.mojo -o /tmp/stream-invalid-borrow
pixi run --manifest-path mpkgs/effect/pixi.toml mojo -I /tmp/mandrill-effect-stream -I mpkgs/effect/tests/stream mpkgs/effect/tests/stream/positive/borrow_value.mojo
```

The negative exits one at the marked `with_item(0,borrow)` expression: a
reference-returning callback cannot provide an owning result. Changing only that
helper to `number` compiles, runs and prints True. The source/fold callback roles
also preserve a common Item and expected E at specialization.

Current Rust mapping and remaining work:

| Rust surface | This slice / outstanding behavior |
| --- | --- |
| Prepared stream pull / contextual pull | Singleton poll protocol and RunContext checkpoints; general batch/async-iterator adapters remain |
| Prepared chunk ownership / pop / iteration | Affine fixed output batch, borrowed inspection and owned pop; reusable chunk-pool API, slice API and iterator protocol remain |
| Prepared collect | Fixed compile-time output bound, real refusal, overflow and retirement verified; checked dynamic capacities remain |
| Prepared fold / fold value | Admitted accumulator, ordered steps, early termination and retained output verified |
| Ordinary stream open / scope | R-selected lazy factory and protected poll-close implemented; general scoped reader/factory facade and provider-owned source integration remain |
| Stream map_effect / prepared map / rechunk | Admitted synchronous singleton map now implemented; whole-batch staging, rechunk and asynchronous transforms remain |
| Stream buffer / merge | Bounded interleaving/backpressure/provider qualification remain |
| Stream provide_some / map_error | Stream-specific adapters remain; returned Effects retain existing explicit projection/error APIs |
| Stream from_async_iterable / effect variant | Native async iterator and frame-placement qualification remain |
| Sink new / run / for_each | Free typed collect/fold builders provided; general sink descriptions and effectful per-item consumption remain |

Known source/control/output layouts are admitted physically. Captured pointees
and arbitrary callback working sets are not inferred from handle size. This
slice does not establish whole-program allocation coverage, arbitrary pipeline
depth, native async frame placement, every driver-loss cleanup outcome or all
remaining Rust stream/sink families. These are open work, not a scope cutoff.

Element transforms and filtering now live in `effect/stream/stream_transform.mojo`.
`StreamPlan` is a zero-capture compile-time descriptor; runtime input binds at
`collect`, `take` or `fold`. Named helpers work in either composition order:

```mojo
comptime pipeline = stream_plan[Int, Source, Env, source]().filter[even]().map[
    Mapped, double, select_stage
]()
var program = pipeline.take[2, on_memory](100, construction)
var batch = program.run(env, Policy()).take()
```

A map's selector obtains an owning PreparedMemory handle through R. Its first
output reservation precedes the upstream factory; later reservations precede
upstream pulls and mapper calls. Refusal therefore leaves both upstream state
and business callbacks untouched. The mapper consumes A once and returns full
`Exit[B,E]`. Published `MappedValue[B]` owns the actual stage slot; borrowed
inspection retains it, while `into_value` moves B out and returns that slot.

Filtering borrows its predicate input. Accepted items transfer their original
ownership; rejected items retire immediately. It examines at most one item per
poll so an all-rejected source remains cancellation-cooperative. Filtering adds
no output pool. A consuming predicate is rejected by its compile-time role.

This singleton map slice intentionally exposes its output lease. Retaining a
mapped value in a collection retains that stage slot too; a complete collection
needs an additional available reservation to probe upstream end. A known-bound
`take` avoids that extra pull. A fold can consume `MappedValue.into_value` per
step; the verified 100-item mapped fold reuses one actual upstream payload slot
and one actual stage slot. Transfer into general raw-B chunk storage, explicit runtime mapper/predicate
capture replay and asynchronous mapper frames remain future parity work.

The canonical runtime target now also executes:

| Fixture | Additional evidence |
| --- | --- |
| `transform.mojo` | Lazy map/filter composition both orders; exact removed/transformed drops; initial and retained-output pool refusal/recovery; direct pull retry without upstream advance; mapped output survives source; finite collection and all-filtered empty result; one-slot mapped fold reuse |
| `transform_cleanup.mojo` | Mapper/predicate expected error 7 plus close error 9; cancellation skips a pending mapper; cancellation after a rejected item; observers/classifiers stay pending until close settles; exact input/stage ownership retirement |

The transform qualifier artifact was produced with:

```sh
mkdir -p /tmp/mandrill-effect-stream-transform
pixi run --manifest-path mpkgs/effect/pixi.toml mojo precompile mpkgs/effect/effect -o /tmp/mandrill-effect-stream-transform/effect.mojoc
pixi run --manifest-path mpkgs/effect/pixi.toml mojo -I /tmp/mandrill-effect-stream-transform -I mpkgs/effect/tests/stream mpkgs/effect/tests/stream/run.mojo
```

Additional paired probes use the same two import paths:

- `negative/borrow_mapped.mojo` fails at `MappedValue.with_value(borrow)`; the
  positive neighbor substitutes `mapped_number` and prints 2.
- `negative/consuming_filter.mojo` fails at `filter[consuming]` because that
  predicate consumes Item; the positive neighbor substitutes `even` and prints 2.

The current Rust `PreparedMap` and `Stream::map_effect` supply transformation
ordering/ownership/admission precedents. No existing public Rust stream filter
was found in this revision; filtering here was an agent-added extension, rather than a user requirement
or a claim that a matching Rust method was translated. Whole-batch staging,
rechunking, stateful capture replay, effectful/asynchronous mapping and remaining ordinary facade methods
are still open. No shared graph/capture code or executor/allocator was added.

Stored-capture compatibility now uses the package's shared ownership validator.
Cold recipes check I before erasure; source admission checks P, Item and Error;
folds also check S, and map stages check B. The audited owner wrappers recurse
through those application types rather than treating opaque lease/variant
storage as automatic ownership evidence. Their unsafe hooks attest only the
reviewed owner-header/layout protocol; explicitly unsafe constructors continue
to require owning payload dependencies. Immediate factory inputs that are only
inspected and never retained are not made owning by this check.

The isolated compiler pair `pass/stream_owned_input.mojo` and
`fail/stream_borrowed_input.mojo` stores a closure that reads a local String.
Owning `{var message}` builds a reusable program that runs twice after the
builder returns. Borrowing `{message}` fails before storage erasure. The pair
uses no fixture imports and was built against only
`/tmp/mandrill-effect-capture/effect.mojoc`; the positive executes successfully,
and the negative exits one with the shared borrowed-capture diagnostic at its
marked caller. The existing packaged transform/cancellation suite also passes
under those guards. No stream behavior was added in this compatibility pass.

The focused native retirement consumer is `native_retirement.mojo`. Its assertions
cover a same-queue cleanup producer, source/payload retention through protected
close, exactly one source interrupt, and driver-loss defect 7101 combined with
typed close error 9. These are source assertions, pending execution of the
current implementation after the whole-plan gate opens. That fixture is a
separate entry point from `run.mojo`.

Compile-only commands from the repository root (do not run their outputs):

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml mojo precompile mpkgs/effect/effect -o /tmp/mandrill-effect-stream/effect.mojoc
pixi run --manifest-path mpkgs/effect/pixi.toml mojo build -I /tmp/mandrill-effect-stream -I mpkgs/effect/tests/stream mpkgs/effect/tests/stream/run.mojo -o /tmp/mandrill-effect-stream/stream-suite
pixi run --manifest-path mpkgs/effect/pixi.toml mojo build -I /tmp/mandrill-effect-stream mpkgs/effect/tests/stream/native_retirement.mojo -o /tmp/mandrill-effect-stream/native-retirement
```

Create the temporary output directory before these commands. A successful build
checks the specialized source; it does not establish progress with one worker,
retirement order, context continuity, report delivery, or allocation routing.

`from_iterable[I,A,E,R,count,factory]()` builds a stream plan from a factory
returning a fresh owned `Array[A,count]` for each run. Items may be move-only;
source admission precedes the factory, pulls transfer one item, and close retires
unread values. An overload accepts an `OwnedStreamIterator` factory; `PreparedIterator`
wraps the shared runtime-capacity `PreparedValues` buffer and moves items in
input order. Custom iterators can own their prepared state without a static
item count.

`StreamPlan.map_effect` retains an explicitly selected owning inner environment
and one nested graph per accepted item. Its output stage and extra close-custody
record are admitted before upstream construction. A pending child keeps its
recipe/environment/source alive; close settles that child before upstream close.
`run_for_each` consumes the resulting unit effects in order and returns unit only
after source cleanup, using the same graph and sink machinery.

`provide_some` accepts explicit projection, pull, and close roles because the
existing prepared source protocol does not receive R at each poll. Projection
runs once at opening and once per logical pull; a pending pull retains that
selected environment across polls. Close receives the original opening owner.
The pull role must use the projected environment for its contextual work; no
source's hidden environment is silently replaced.

`map_error` currently supports same-type E mapping for arbitrary sources, reusing
all existing cleanup records. Opening, pull and close failures use the same mapper;
interruption, defects, refusals and provider failures retain their channels.
Changing E for unknown cleanup demand still requires the planned preadmission
protocol and remains an open part of Rust stream parity.

Focused consumers are `effectful.mojo`, `provision.mojo`, and
`error_mapping.mojo` in this directory. They check reusable move-only iterable
inputs, pending mapped cancellation, ordered effectful consumption, projection
timing across pending polls, original cleanup environment, and opening error
channel preservation.

`collect_prepared` accepts an R-selected initializer for a runtime-capacity
`PreparedValues[Item]` and uses the existing fold ownership/close path. The returned
`FoldValue` transfers the actual owning buffer through `into_value`; ordinary
`collect`/`take` continue to expose their compile-time fixed result arrays.
