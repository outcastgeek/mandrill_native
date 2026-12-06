# Cache observation and weak claim retirement

This focused change addresses review 2 CRIT-5 / RV15. The Rust reference inspected
at revision `41818eeb0383b601f06a63f1ebec79febf1f88c9` is `clone_observed` and
`observe_with_cleanup` in `crates/effect/src/cache.rs`, plus `AssociationClaim::drop`
and prepared association selection in `crates/effect/src/weak_cache.rs`.

`clone_observed` borrows the retained source outcome and clones shared ownership,
including its primary failure and ordered cleanup failures. It does not consume
the source report. Invalidation changes the observed primary to interruption
while retaining finalization cleanup failures. A retention or destination refusal
is reported separately as `MemoryError`; the cache lookup maps that error through
its existing `index_error` path. The original source outcome remains available.

Observation rollback returns its private cleanup destination to reusable
admission. `_recycle_observed_cell` now checks that the record has exactly one
owner, is initialized, and is not shared. An unmet check raises
`MemoryError.InvalidLayout` before changing the record. The memory gate is
released before the owning lease can retire on either path, avoiding reentrant
retirement under that gate. Valid recycling moves out the initialized cleanup
record, drops its cloned failure ownership, and returns the same physical slot
as an uninitialized reservation. This replaces the assertion at that boundary;
it does not introduce a new allocator or admission protocol.

If cloning a later cleanup fails, the observation path recycles the temporary
destinations and restores the caller's admitted cleanup carrier for retry. The
`CacheCleanup` overload clears its accumulated tail and restores that carrier;
head-admission refusal occurs before consuming an existing tail. Prepared clear
can reuse its reserved destinations rather than allocating replacements. These
rollback guarantees concern the valid private destinations created by observation;
the checked InvalidLayout result is not a promise to repair externally corrupted
ownership metadata.

Weak prepared association selection counts unpublished claims per generation.
`Associations.release_claim` returns True only when it decrements a positive
pending count. Zero or missing generations return False without subtraction;
ordinary tables have no counted generation claims and return False. Prepared
rows are pruned after lookup, retaining rows with pending claims or live weak
entries. A stale generation cannot release a newer generation's count.

This is counted release: two accepted claims sharing one generation need two
releases. Calls after the count reaches zero are harmless; repeated calls while
other claims remain each consume one count. `AssociationClaim` is affine and its
non-raising destructor invokes the release callback once while retaining its
owner. The runtime callback serializes table access and ignores the Boolean
status. Raw claim destruction has no result observer and creates no fabricated
Effect outcome or error channel. Rust supplies the counted ownership precedent;
Mojo's checked decrement additionally avoids an assertion or unsigned underflow
when no counted claim remains.

The source fixtures `tests/cache/observation_recycle.mojo` and
`tests/cache/weak_claim_release.mojo` express physical refusal/retry, unchanged
original failure and cleanup order, prepared destination reuse, counted releases,
zero/missing releases, live-row retention, pruning and generation reuse. Current
work is source and compile-only qualification. Runtime execution remains deferred
by the whole-plan gate; compiler success does not establish those assertions.
