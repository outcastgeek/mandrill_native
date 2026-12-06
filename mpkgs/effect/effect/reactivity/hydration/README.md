# Hydration

`HydrationSchema[A]` retains the exact application codec, stable `AtomId`,
`RecordVersion`, selected memory, and explicit JSON limits. The wire record has
exactly `atom`, `version`, `revision`, and `value`. Decode rejects duplicate or
unknown fields, wrong identity/version, and non-positive or non-integer
revisions. Child codecs run unconfigured; the complete wire record uses strict
wire limits. `RecordVersion` preserves its spelling and rejects only Unicode
whitespace-only versions.

`export_atom` holds the source's mutation permit while reading the immutable
payload and its revision and encoding the record. `import_atom` and
`import_owned_atom` decode before acquiring that same permit. `only_if_newer`
requires a strictly newer revision. `force_monotonic` retains a newer incoming
revision or increments the current revision; its outcome always reports
`forced=True`. Exhaustion fails before changing the source. Publication commits
value and revision together and protects the subsequent invalidation and permit
release. A committed invalidation failure retains the source error.

Ordinary bytes are owned `EncodingBytes` or caller-admitted
`SharedPreparedBytes`. `RecordBytes` carries either owner for heterogeneous
ordinary batches. `HydrationSet[R]` registers typed schemas and retains already
typed Effect graphs; application payloads are never downcast. Export is reusable
and follows stable identity order. Import consumes its input once, validates all
routing identities and duplicate records before the first mutation, then records
each expected outcome in input order. Each atom has its own snapshot/commit
boundary; the batch is not a multi-atom transaction. Defects, interruption and
finalization failures remain full Effect failures rather than per-record data.

`PreparedHydrationCodec` writes directly to the selected `JsonWriter` and reads a
borrowed `PreparedJsonValue` into an owned application value. Prepared encode
reserves both writer and validation document before invoking the codec. A
successful `PreparedJsonOutput` retains its real writer/output lease. Prepared
decode holds its parser document through the codec read. Root physical schema
refusal is preserved as `PreparedHydrationError.Memory`; logical issues retain
the Hydration/Schema arm.

`PreparedHydrationBytes` owns either a caller-admitted byte buffer or a prepared
JSON output. Its `with_bytes(inspector)` method lends the exact bytes to a typed
`HydrationBytesInspector`, whose result must be owned. `into_parts()` transfers
the original owner. This scoped borrowing API avoids extending a variant-arm
borrow or copying into an unselected allocator.

Prepare a `PreparedHydrationSet[R]` using a `MemoryPlan`, schema services, explicit
capacity and a caller-selected `PreparedMemory` bridge. Register its schemas,
then consume it with `into_shared()` to obtain `SharedPreparedHydrationSet[R]`.
The transition corresponds to the immutable shared set used by the reference;
registration cannot mutate a table retained by running page programs.

The fixed binding buffer and independent output/input/outcome page pools use
actual compiler layouts. Their `storage_bytes` demand excludes the separately
supplied graph bridge and schema services. The bridge exposes its real physical
slot inventory and layout; Mojo graph recipes do not claim the reference
executor's four-cell bridge geometry. Every graph admission uses the supplied
memory capability and returns its actual typed physical refusal.

A returned page owns its record/byte leases until retirement. `next_cursor()`
borrows its optional exclusive lower bound; `into_next_cursor()` transfers that
identity and retires the page. `take_records()` lends a drain over actual record
owners. An input page's `try_push` returns the original byte owner on saturation.
Import reserves its outcome page before routing the complete input, and only
then executes the selected mutations. Failure or cancellation retires incomplete
pages and their retained byte owners once. Consumer sources cover these contracts. Runtime execution remains gated by
the whole-plan rule.
