# Scoped Stream Combinators, Concurrency, and Suspended Bodies

`effect.stream` (re-exported from `effect`) provides full scoped `Stream[A, E, R]` parity with `crates/effect/src/stream.rs`:

- **Chunk ownership**: `Chunk[A].into_iter()` returns `ChunkIntoIter[A]` (allocation-free owned iterator over inline and batch chunks).
- **Scoped constructors**:
  - `Stream.from_pull` / `Stream.from_pull_future_with_storage`: acquire a scoped resource `T` in the opening `SharedScope[E]` with protected release and pull `Chunk[A]`.
  - `Stream.from_iterable`: fresh `OwnedStreamIterator` per opening, moving items out without cloning.
  - `Stream.from_async_iterable` / `Stream.from_async_iterable_effect`: cancellation-aware `AsyncStreamSource` with error mapping and single-shot scope disposal.
- **Combinators & prepared consumers**:
  - `Stream.map_effect`: ordered effectful transformation across `One`, `Values`, and `End`.
  - `Stream.provide_some`: projects `Outer` to `R` at both opening and pull.
  - `Stream.map_error`: maps opening, pull, and owned child-scope cleanup failures `E -> F` via `scope.child`.
  - `Stream.run_collect`: reserves `PreparedChunkValues[A]` from `PreparedChunkPool[A]` before opening, enforcing optional logical `limit` (`LibraryDefect.StreamCollectionLimitExceeded`) and physical capacity (`MemoryError.NoSlot`), closing scope before publication.
  - `Stream.run_for_each`: consumes items in order inside a prepared scope and settles scope cleanup before returning.
- **Bounded concurrency (`effect.stream.buffer`)**:
  - `StreamBufferOptions(capacity, pull_batch)`: validates positive bounds.
  - `Stream.buffer`: forks a scoped producer child fiber via `HasTaskSpawner`, draining queued values before terminal outcomes and interrupting on downstream cancellation.
  - `Stream.merge`: forks two scoped producers into a shared bounded buffer; drains queued values before terminal failure, cancels the peer producer on first failure, and ends only after both sources finish.
- **Caller-funded suspended bodies (`effect.stream.body`)**:
  - `StreamBodyMemory[A, E]`, `StreamContext[A, E, R]`, `StreamBodyProducer`, `stream_from_body`: prepares body, emission, cleanup, child-scope, and panic pools in R storage.

## Tests and Example

- Positive test: [`tests/stream/concurrency_and_combinators.mojo`](../tests/stream/concurrency_and_combinators.mojo)
- Negative capture-audit test: [`tests/stream/negative/borrowed_buffer_item_rejected.mojo`](../tests/stream/negative/borrowed_buffer_item_rejected.mojo)
- Runnable example: [`examples/stream_concurrency.mojo`](../examples/stream_concurrency.mojo)
