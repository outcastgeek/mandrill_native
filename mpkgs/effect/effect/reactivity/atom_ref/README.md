# Mutable sources and observed dependencies

`AtomRef[A]` binds one immutable value snapshot and a nonzero revision to a
registration owner. Cloning a reference retains the same value, revision and
mutation semaphore; application values need no copy operation. Direct `read`
does not register a dependency. A tracked `AtomReadContext.read` holds the source
mutation permit across the registry version check and snapshot acquisition.

Each context retains the first version of each dependency it actually reads.
Contexts share observations across clones. Regional construction admits both the
observation row and its publication snapshot before evaluation. `collected`
transfers the snapshot once; another collection reports the actual `NoSlot`
refusal. Observation identities remain sorted by their canonical atom identity.

A source write consumes its input once after acquiring the mutation permit. The
publication guard checks registration ownership and commits graph invalidation
metadata before installing the value and its next revision. A rejected guard
leaves the current value and revision unchanged. Committed invalidation is
attempted during protected cleanup before releasing the mutation permit.
`CommittedWithoutInvalidation` reports that the authoritative source changed
but its dependents may require reconciliation. Registry and publication failures
retain their original causes and cleanup failures retain compound outcomes.

`AtomRefMemory[A]` retains the caller's subscription storage, semaphore storage,
recipe memory, revision allocator and scoped execution descriptor. Source
construction admits its fallible physical controls before registration, so an
allocation refusal does not leave an orphan source registration. Ordinary
operations likewise use the supplied R allocation authority rather than an
ambient allocator.
