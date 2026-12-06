# Config

`effect.services.config` implements `ConfigPath`, pure `Config`, synchronous
`PreparedConfig`, effectful `EffectConfig`, their defaults, and ordinary and
prepared memory sources. `effect.services.prepared_config` supplies
`PreparedConfigStoreSource`, `PreparedEffectConfig` and
`PreparedEffectConfigWithDefault` in the prepared source's selected error family.

Paths contain consumer-chosen ordered segments. No delimiter, environment
variable spelling, file format or provider is selected. `ConfigPath(segments,
controls)` moves an owning `List[String]` into an admitted shared record;
`ConfigPath.prepare(segments, bytes, controls)` copies borrowed UTF-8 segments
into prepared byte ownership. Both reject an empty path and Unicode-blank
segments. `try_clone`, comparisons, `count`, `segment` and borrowed `segments`
preserve content and ownership. Borrowed views remain tied to their path.

`ConfigError[SourceError]` keeps Missing, Invalid and Source distinct, with the
requested path, structured `SchemaIssue`, or original source error accessible
through borrowed getters. Formatting and representation formatting expose only
the error kind. Raw values, issue text, paths and provider diagnostics remain
redacted. The additional Storage case carries actual admission refusal when a
synchronous operation cannot retain metadata; effect construction and runtime
refusal also retain the core Effect refusal channel.

`MemoryConfigSource(states, entries)` is a shared growing table in the caller's
R-backed `PreparedValues`. `set` returns the previous immutable document owner;
physical refusal returns `ConfigSetRefusal` with the unchanged submitted value.
`remove` returns the retained value and retires the key outside the store gate.
Checked aliases observe replacements immediately. `load[R]` is cold and reads
current state when run. Existing path and document owners are retained instead
of copying strings or entire JSON trees.

`PreparedMemoryConfigSource[entries,segments].prepare(...)` provisions all entry
records, segment spans and key backing before use. The constructor accepting an
existing `PreparedBytePool` is also available. `PreparedMemoryConfigCapacity`
has `demand[entry_bound,segment_bound]()`, returning
`PreparedMemoryConfigDemand` with region, state/entry, segment and key demand.
The calculation reflects the matching Mojo component geometry; document
storage and a containing memory plan are separate. Replacing an existing entry
works at cardinality capacity. New-entry refusal checks segment and byte demand
before mutation and returns the original value for retry. `try_get`, `try_clone`
and `remove` retain the real document lifetime. Shared state remains visibly
retained through every stock-lock release.

`PreparedConfig(path, pure_codec, controls).try_load(environment, context)` uses
the environment's `HasPreparedConfigStore` capability. It checks the complete
managed JSON representation against policy before decoding. A pooled supplied
context is checked-retained, sharing its invocation counters. Existing unpooled
contexts retain their policy-description convenience behavior, creating fresh
local counters for a synchronous load.

`Config(path, pure_codec, controls).load[R](construction)` selects the current
`HasConfigSource` and `HasSchema` capabilities from R for every run. `EffectConfig`
uses an actual `schema.effect.Codec` and checks that R is its decode environment.
Loading and default validation never require an encode-environment value.
Definitions, checked clones and `path()` are inert. The usual
`prepared[factory=...]()` DSL composes these existing Effect constructors.

`with_default` stores an owned capture and a thin factory. The pure factory
returns an owned value; the effectful factory returns an Effect in the decode
environment. Only absence invokes it. Present null, invalid data and source
failure follow the ordinary lookup/decode path. The owned default is checked
through a genuine independent borrowed validator; a missing or rejecting
validator produces Invalid without encoding, replaying or copying the value.
Ordinary defaults can be replaced with another `with_default` call.

Ordinary effectful error conversion uses the core's growing mapper. The default
source, codec and default-factory cleanup bound is unknown (`-1`); consumers do
not have to supply a finite witness. Mapping admits destinations for the actual
cleanup count, then maps the primary and ordered cleanup errors eagerly once.
Actual target admission refusal keeps the complete original source in the
consuming `Refusal` cause. Explicit nonnegative bounds remain available for
callers deliberately selecting a bounded path.

Each mapped Config error retains its own immutable path view. If checked path
retention itself refuses, Storage carries the actual `MemoryError` together with
the original source error or schema issue; those payloads are preserved. Error
formatting still redacts all path and provider contents. The ordinary regression
includes an unknown-bound default with distinct primary and two cleanup errors.

Prepared loading uses `PreparedConfigSource` and `HasPreparedConfigSource`.
The associated `SourceError` identifies lookup failures, while `LoadError` is
the shared root error. `PreparedConfigFailure[D]` and
`PreparedConfigLoadError[D]` expose these roles. A prepared memory source
implements this capability directly. `PreparedConfigStoreSource` adapts an
owning synchronous store using a retained mapper capture and thin function.

`PreparedEffectConfig` takes a genuine `schema.prepared_codec.PreparedCodec`,
an explicit `PreparedParseContextPool`, `SchemaPolicy`, and metadata-error
mapping. `new` supports the standard ConfigError root; `new_mapped` selects a
different root family. `load(EffectConstruction)` creates an owned reusable
recipe. One context root is admitted before source access, then shared through
representation checking, decode and default validation. Source, codec and
default Effects keep the same root error, so defects, interruption and full
cleanup outcomes pass through without early classification or a type-changing
error-map capacity restriction. Missing defaults are lazy descriptions in the
decode environment, with owned payloads and independent validation.

The Config dependency `schema.context_pool` supplies genuine prepared roots
and immutable independently retained paths. Clones share node, pattern and
issue counters; child paths retain their own snapshots; `fresh()` admits an
independent invocation. Capacity/demand, root/path refusal and checked retention
are explicit. The final path loan retires its segment owners before the slot
can be reused. Selecting `with_json_validation()` uses the existing complete
scratch-free traversal over immutable document links; `try_json_context`
refuses when that validation capability was not selected. This dependency does
not establish closure of the separate Schema family.

Build the package and run the focused consumers:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml package
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -I dist/mojo -I mpkgs/effect/tests/config mpkgs/effect/tests/config/run.mojo
```
