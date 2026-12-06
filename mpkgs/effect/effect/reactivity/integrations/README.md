`AtomCache` checks its handle-local TTL against the wall clock selected by `R`.
The shared refresh semaphore serializes requests. Only a successful settled
generation that remains current in the registry receives a completion timestamp.
Forced refresh bypasses freshness; expiry itself does not publish.

`PersistedAtom` uses the existing key-value store capability. Loading distinguishes
missing, expired and imported records. Saving requires
`ConditionalKeyValueStore`; only its acknowledged `Written` response reports a
successful write. A conditional conflict retains the actual backing revision.
Expected backend write failures remain `UncertainWrite`, since the provider may
have committed before acknowledgement was lost.

Mojo's checked owner retention can refuse while retaining the key for an
`UncertainWrite`. Its key is therefore an
`Outcome[SharedPreparedBytes, MemoryError]`: success retains the original key;
failure retains the exact retention refusal. Both cases preserve the original
backend cause and the uncertain-write role. This is the Mojo ownership
adaptation; it does not reclassify the write as a hydration failure.
