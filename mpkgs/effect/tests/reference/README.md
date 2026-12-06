Reference contracts were translated from current Rust revision
`52fa8be5b85cfe2503bdc3c734b0775d76e68260`:
`crates/effect/src/reference.rs`, `prepared_atomic_ref.rs`, and the reference
cases in `tests/synchronization.rs`.

`AtomicRef[T]` and `PreparedAtomicRef[T]` name the same physically admitted
shared cell. `prepare(memory, initial)` returns either the cell or a
`ReferenceRefusal[T]` containing both the MemoryError and original input.
`take_initial` transfers that rejected input for a retry. `try_clone` fallibly
retains the existing backing. Neither requires Copyable T.

`with_now` borrows T under the gate and returns owning B. `modify_now` computes
(B,T), commits the replacement, releases the gate and destroys the old T.
`try_modify_now` additionally preserves installed state when the callback
returns an expected E. `modify_in_place_now` mutates existing storage and does
not promise rollback. `replace_now` transfers old ownership to its caller;
`set_with_now` runs its factory before locking and retires the old T after
unlocking. Callbacks under the gate must not reenter that same reference.
This follows Rust `crates/effect/src/reference.rs:104`: `Ref.with` retains
`Mutex<A>` while calling `inspect(&value)`. Unlocking a mutable inline T around
inspection would permit reentrant replacement to invalidate that borrow.

The implementation uses Mojo's `std.utils.lock.BlockingScopedLock` and
`BlockingSpinLock`, not a custom synchronization FFI. The cell contains the lock
and value inline. `storage_bytes`/`storage_alignment` describe that actual cell,
excluding slab metadata, padding and storage owned by T. Library operations do
not allocate while holding the value gate. Application callbacks must satisfy
their own allocation contract; their allocation behavior is not inferred from
the callback handle's size.

On the pinned macOS arm64 runtime, export-trie/disassembly inspection found:

- `InitializeSpinWaiter` at `libKGENCompilerRTShared.dylib:0x3210` only stores zero
  into the caller word; `DestroySpinWaiter:0x3244` returns immediately.
- `SpinWaiter_Wait:0x3218` updates that word and uses instruction/backoff steps,
  then calls `SpinWaiterBase::yieldToOS` in `libAsyncRTRuntimeGlobals.so`.
- `yieldToOS:0x39c34` calls `sched_yield` or libc++ `this_thread::sleep_for` with a
  stack duration; those inspected functions contain no allocator call.

This is static evidence for this binary/target, not a whole-program allocation
trace or qualification of another runtime build.

`HasAtomicRef` selects a typed reference from each invocation's R.
`inspect_reference` and `modify_reference` are cold Effect descriptions and
preserve expected callback E. `set_reference_with` constructs its replacement
through R before locking. `make_reference` admits each independent cell before
calling its initial factory; physical refusal remains an unclassified runtime
reason until the exhaustive run policy. Factory failure rolls the reservation
back. Output admission happens before any of these callbacks.

External package verification:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml mojo precompile mpkgs/effect/effect -o /tmp/effect.mojoc
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -I /tmp mpkgs/effect/tests/reference/core.mojo
```

Substitute the other positive filenames in the consumer command:

| Fixture | Evidence |
| --- | --- |
| `core.mojo` | Shared move-only state; borrow, modify, in-place mutation and replacement |
| `refusal.mojo` | Real full pool preserves original input, retry, sharing-owner refusal, expected update failure |
| `destructor.mojo` | Another MAX CPU worker reads the replacement while old-value destruction is held |
| `threads.mojo` | Two independent MAX CPU lanes perform 20,000 compound updates with no lost transition |
| `lifetime.mojo` | Backing survives its creator; final shared owner releases the physical cell |
| `effect_bridge.mojo` | Cold services, exact expected E, independent factory results, factory outside gate, real refusal skips work |
| `positive/borrow_value.mojo` | Owning read result accepted |

`negative/borrow_escape.mojo` fails at the marked `with_now(borrow)` call because
a reference-returning callback cannot provide owning B. Replacing only that
helper with `inspect` gives the positive neighbor and returns 17.

The MAX tests use `MAXCPUProvider`/`MAXParallelOperation` with separately created
CPU contexts and admitted job arrays. MAX owns its internal runtime allocations;
these tests do not establish that those allocations are backed by R.

Remaining Rust conveniences include explicit cloning snapshots and stored-input
`make`/`set`, plus the shorter `update` spelling. Arbitrary cloning may allocate
under the gate; the verified API instead exposes borrowed inspection and fresh
owned factories. Panic/destructor-defect conversion and allocator traffic under
all supported runtimes still need qualification. No facade exports were changed.


A follow-up ownership audit moved replacement through a mut-self cell method,
so owned Optional field extraction is not projected directly from an untracked
pointer. `lease_payload.mojo` verifies exact physical ownership when T itself is
a SlotLease: both old/new leases remain live after replacement, old retirement
returns exactly one, and final reference retirement returns the other. This
probe passed before and after the hardening; it does not claim a reproduced
reference defect from the separate clock compiler regression.
