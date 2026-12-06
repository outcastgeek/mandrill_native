# Public type roles

Import public APIs from `effect` or the relevant subpackage. The root preserves
existing short names and offers explicit names when two domains use the same
word: `ConcurrentQueueError`, `PersistedQueueStateError`, `EventJournalError`,
`TransactionJournalError`, `PreparedPullStream`, `MemoryCacheKey`, `DataRequest`,
`ServiceDiagnostics` and `PoolShutdownOperation`.

Equal numeric error codes from different domains do not make their error types
interchangeable. Likewise, a generic storage record is not a checked application
identity. The conversion between them still validates the original role and
ownership requirements.

| Surface | Distinct canonical roles |
|---|---|
| Cluster | Checked records and message results, `Provider*` encoded records and activation decisions, and `PooledClusterClaim` / `PooledClusterClaims` page owners. Provider status and scan inputs are explicitly named `ProviderActivationStatus` and `ProviderMessageScan`. |
| Workflow | Checked public records, `Stored*` provider/history records, `FixedWorkflowHistoryCursor` / `FixedWorkflowHistoryPage`, dynamic prepared pages, and `WorkflowActivityCommand` transport payloads. |
| Eventlog | Typed event definitions versus `EventMetadataView`; current pooled journal/retention APIs versus the distinct supported `Fixed*` journal/retention APIs. |
| Persistence | Current pooled/ordinary providers versus existing `Legacy*` fixed provider/batch names; `QueueScan` describes a request and `QueueScanPage` owns a result. |
| Cache | Public identity-keyed `WeakCache` versus the direct-module `CacheWeakOwner` nonowning identity. |
| Schema | `TypedTaggedEnumBuilder` and `PreparedTypedTaggedEnumBuilder` carry compile-time branches; runtime `TaggedEnumBuilder` and its prepared wrapper carry runtime registrations. |
| Pools | `PhysicalPoolLease[T]` owns a reusable initialized cell; resource `PoolLease[T,E]` participates in counted resource return and cleanup. |

Former direct-module names remain exact `comptime` aliases to their original
types. Those aliases preserve source compatibility; they do not convert one
role into another or bypass validation. A fixed-capacity API remains supported
where exposed; a naming distinction does not declare it deprecated.

Implementation-scoped names such as JSON/binary traversal budgets and journal
inventory records remain in their modules. They are not promoted into the root
API merely because another module uses the same word.

The journal facade is `effect.workflow.journal`. Native execution imports use
`effect.runtime.async_run`; the redundant root `effect.async_run` shim has been
removed. See `examples/nominal_roles.mojo` for public domain error imports.
