# Schema

The current implementation uses application-admitted storage for JSON documents,
decoded text, traversal scratch, immutable schema nodes, annotations and output.
The complete current Rust Schema family remains the parity target. The
[caller-R workflow source](../examples/schema_workflow.mojo) defines a concrete
`Application`, scalar and collection directions, cold Effect decoding, checked
ordinary/prepared JSON output and representation export. Callers select and
provide every memory, parser, writer, issue and context authority.

`effect.schema.json.PreparedJsonParserPool` preallocates document node/text/stack
buffers. `parse(input, context)` returns an immutable owning `JsonValue` subtree.
Document slots remain occupied until their last value/string view retires. Logical
byte, depth, node and collection limits are independent of physical exhaustion.
Duplicate-field policy supports reject, keep-first and keep-last. Parsing and
writing use iterative traversals. Numbers retain their original exact token;
integer access checks the requested range, and floating access rejects infinity.

The public `effect.schema` facade exports the implemented codec, representation,
context, diagnostic and collection families. `JsonParser(memory)` is the ordinary
R-grown parser and uses the same grammar and immutable document engine without
startup-prepared document quotas. Its configured parse accepts an explicit
`ParsePolicy`; its unconfigured parse applies grammar and actual storage checks.
Borrowed `PreparedJsonValue` traversal keeps the source document borrowed.
`kind()` exposes the existing tag, while `prepared_kind()` returns the closed
`PreparedJsonKind` value, including the boolean payload. Neither operation
retains another document owner.

`configured(codec, policy, memory)` eagerly prepares the codec AST under the
selected limits and returns `ConfiguredCodec`. Its once directions consume one
input and report `InputConsumed` on reuse. Reusable `parse` creates a fresh
invocation context per run. `with_context_pool(pool)` selects the actual prepared
context inventory; `parse_prepared` requires that inventory's JSON-validation
capability and the caller's parser pool. It preserves the source's separate
schema traversal and JSON nesting bounds.

`format_diagnostic_text` reserves text in the selected `PreparedIssueMemory`
before formatting. `prepared_unknown_field` selects the context's full issue
owner before its explicit fallback. `prepared_issue_at` preserves physical
causes while using that context's actual prepared or ordinary path authority;
its optional ordinary fallback is an explicit `PreparedMemory` owner. Missing
storage returns `UnsupportedRunContract`; these helpers create no diagnostic
bank or implicit allocator.

`parser.admit_object(policy)` returns `PreparedObjectAssembly`, retaining the
same prepared document and counting writer used by the other object adapters.
`insert(name, callback)` checks placement and actual name backing before child
dispatch, then copies the returned immutable subtree into that document.
`PreparedObjectEncoder.encode(deinit self)` supplies a consuming callback that
can transfer a move-only value without retaining it; an owned callable overload
is also available. `finish()` checks final encoded-byte limits through the
retained writer and publishes the original document owner.

The permanent positive consumers have individual `test-schema-*` Pixi tasks.
The `test-schema` dependency group runs all of them; `test-schema-all` aliases
that group, preserving each consumer's separate compilation and execution.
These task definitions do not open the global execution gate.

`PatternPolicy(compiled_bytes, syntax_depth, steps)` checks three nonzero
machine-sized unsigned limits without allocating. Its accessors preserve the
full unsigned range; pattern compilation checks conversion to the engine's
`u32` syntax-depth limit. `CheckedPattern` uses the reference's full
`regex-automata = 0.4.19` Thompson/PikeVM engine through an isolated static
adapter. The pinned Mojo/MAX source audit and narrow last-resort decision are
recorded in the [capability evidence](../../../scratch/plans/mojo-effect-core-2026-12-06/evidence/schema-pattern-capability.md).
The existing literal `StringPattern` algebra remains a separate surface.

`CheckedPattern.new(source: StringSpan, policy, controls: PreparedMemory)`
retains its spelling and selected memory. `source()` returns a borrow,
`policy()` returns the policy value and `try_clone()` performs checked retention
of immutable compiled state and any selected cache service. Invalid syntax,
failed syntax-depth conversion and exceeded compiled-NFA limits return
`InvalidDefinition`. Compiled bytes bound NFA compilation, not total backend
heap use.

`matches(utf8_bytes)` performs a standalone regex search; full-string matching
requires anchors. `matches_in(utf8_bytes, context)` additionally charges the
shared invocation budget. Both first check `(UTF-8 byte length + 1) * NFA
states` with unsigned overflow detection against the per-search policy. Failure
returns `PatternBudget`. Context charging follows that check and precedes cache
checkout. `SchemaPolicy` accepts a full-range `UInt` pattern budget and retains
its checked signed constructor; invocation counters also use `UInt`.
Cumulative excess returns `ResourceDemand(PatternSteps)` without
committing the failed charge. `resource_demand_unsigned()` exposes the exact
optional `(UInt limit, UInt observed)`; `.expected` and `.actual` are legacy
signed projections saturating at `Int.max`. Cumulative observed demand saturates
at `UInt.max` only on checked machine-sized addition overflow. Native search
failure is propagated separately from a completed false result.

`prepared_cache_demand(caches: UInt)` reports actual regional cache-owner pool
bytes and logical backend stack/state/capture/warmup counts. `region_bytes`
covers the regional header, records and Mojo cache-owner cells; it does not
include regex-native vector buffers or allocator rounding. The backend reports
seven native vector buffers per cache. `startup_arc_controls` is zero for this
Mojo cache service; its regional pool owns sharing instead of another native Arc.

`prepared_wrapper_demand(caches)` separately reports exact Rust ABI
`MemoryLayout`s for the program, temporary warmup and each cache wrapper, plus
checked cache payload bytes and `peak_payload_bytes()`. These wrappers are
placement-initialized in R-owned `BufferLease`s from selected controls and
dropped in place before those leases retire. Layout payload sums are not
allocator-rounded slab totals. The reused engine's internal NFA/vector backing
remains a native dependency allocation boundary; no claim routes those internal
buffers through R or derives their exact bytes from logical entry counts.

`with_prepared_caches(plan: MemoryPlan, caches: UInt)` prepares real exclusive
matcher caches. Its overload with `selected_controls: PreparedMemory` explicitly
selects their wrapper/control authority; otherwise it retains the pattern's
existing authority. Startup constructs and verifies the reference warmup,
initializes each backend cache and resets it to the actual program. Searches
check out those initialized caches, which retain their program owner and return
for reuse. Scarcity remains a physical memory issue. Partial preparation uses
the existing pool rollback, and checked-out leases retain rows beyond service
owner retirement. Ordinary searches instead create a cache using the retained
selected controls. Prepared string/object constraints require genuine selected
cache backing and otherwise return `UnsupportedRunContract`.

The [pattern workflow](../examples/schema_patterns_workflow.mojo) uses Unicode
properties, flags, captures, alternatives, repetition, ordinary/prepared search
and string constraint validation/direct writing. Its concrete source built and
linked at `-O0` with the actual static backend; no produced binary was executed.
The compile-only tasks are `build-pattern-backend`, `build-schema-pattern-demand`,
`build-schema-patterns` and `build-example-schema-patterns`. Consumers using the
matcher link `mpkgs/effect/dist/native/libmojo_effect_pattern.a`. Runtime pattern
results, native allocation behavior and lifecycle outcomes remain unverified
while the whole-plan execution gate is closed.

`effect.schema.codec.PureCodec` provides independent borrowed decode/encode
directions with associated `A` and `Encoded` types. `ValidatingCodec` and
`WritingCodec` are explicit additional witnesses. `JsonWritingCodec` witnesses
checked structural output into `JsonWriter`; encoding alone does not create
that witness. `ReusablePureCodec` adds checked
descriptor retention. `effect.schema.scalar` provides JSON null, Bool, i64, u64,
finite f64, retained strings and exact ordinary-notation Decimal codecs. Decimal
canonicalization uses selected R-owned bytes and does not round through floating point.

`Decimal.parse(span, memory)` accepts signed ordinary base-10 notation with an
optional nonempty fraction, excluding exponent and leading-plus syntax. It
removes leading and fractional trailing zeroes and normalizes negative zero;
its typed failure preserves syntax versus physical-memory causes.
`json_decimal(memory)` represents Decimal as a JSON string and supplies genuine
validation and writing.

`JsonExactNumber.parse(span, digit_limit, memory)` retains the exact JSON-number
spelling, normalizing exponent case and an omitted exponent sign. Coefficient,
fraction and exponent digits all count toward the limit. Comparisons, integer
checks and multiple-of checks avoid floating point; huge exponents stay compact.
Constraints run in declaration order; a nonpositive multiple-of divisor is an
invalid definition. `to_big_integer(max_digits, memory)` produces R-owned exact
integer text, preserving out-of-range versus integer-digit-limit failures.
Ordinary `json_exact_number(constraints, digit_limit, memory)` requires no
prepared parser, writer, output or numeric-scratch quota.
`json_prepared_exact_number(constraints, digit_limit, scratch, memory)` retains
the whole source document and uses the explicitly selected fixed scratch limits.
Both write the stored number spelling. See the
[numeric workflow source](../examples/schema_numbers_workflow.mojo).

`ParseContext.fresh()` starts a new invocation budget. The shared
`effect.schema.validation.check_prepared_json` rechecks an existing immutable
subtree under a new context, including emitted-byte, node, depth and collection
budgets. A document's original parsing policy does not exempt later consumers.

`effect.schema.ast.SchemaAst` retains immutable typed shapes. Recursive references
use checked weak ownership: they remain unresolved during construction and after
the owning graph retires. Preparation caches successful node/depth analysis;
failures do not poison a later larger-budget attempt. Annotation snapshots are
sorted, immutable and replace equal names. `annotate` shares the source shape and
preparation identity; `derive` admits a new shape while retaining annotations.
AST names, patterns and annotation snapshots use `SchemaText`, a closed owner
of existing prepared bytes or ordinary R-grown `EncodingBytes`. Prepared inputs
transfer their existing owner. `SchemaShape.checked_named(source, name, memory)`
and `SchemaAst.annotate_named(name, value, memory)` admit ordinary metadata
directly from selected memory, without checking out a prepared writer buffer.
Reference-definition and representation-error names retain that same carrier.
Resolving a weak reference shares its target shape with empty annotations and
a fresh preparation-cache identity, matching the Rust source. That identity is
admitted from the reference's retained selected memory. Raw inverted range
shapes are rejected by preparation as `InvalidDefinition` and by JSON Schema
export as `InvalidRange`.
Checked names may be empty at descriptor construction; preparation rejects them
after charging that occurrence's node/depth budget. Property, reference and
annotation names retain their source's eager empty-name checks.

`effect.schema.json_schema.export_json_schema` (also available as `json_schema`)
exports a prepared JSON document using
explicit traversal, definition-bank, writer and parser storage. It supports
primitive/literal, sequence/tuple/object/union, checked/encoded views, ranges,
string lengths, patterns and weak references. References check name-to-target
identity and use escaped JSON Pointers; defaults, title and description retain
their source semantics. Wrapper keys replace inherited keys, as in the Rust
exporter. `RepresentationError` distinguishes traversal/definition limits,
unresolved/conflicting reference names, physical refusal and schema failures.
The precision flag follows source constraints: integer token semantics, binary,
opaque, checked/encoded views, non-scalar string lengths and some pattern forms
are approximate. Newly encountered reference targets are visited immediately,
before later siblings, so logical traversal limits retain Rust's depth-first
order. Completed named definitions remain in admitted staging until the result
is assembled. Definition names and exported object keys are ordered
lexicographically; the freshly parsed unpublished document is relinked in place
without another tree allocation.

`JsonWriter` enforces exactly one root value, paired array/object containers,
one value after each property, duplicate-name rejection and explicit byte/depth
limits. A failed operation poisons further output. Scalar methods preserve
integer width and normalized numeric spelling. `tree(value)` iteratively emits
an existing JSON value through the same checks. Codec `boundary()` and
`complete_value(boundary)` check writer identity, container identity/counts and
exactly one complete child value; a child cannot replace its caller's container.
Raw `Writer` fragments do not establish a checked JSON value.

`JsonWriter.new(policy, memory)` grows only in selected R memory. `finish()`
transfers its actual typed byte prefix and retained growth authority into
`EncodingBytes` without allocating or copying. `with_sink(policy, sink, memory)`
owns a typed synchronous `JsonWriterSink`; successful fragments are committed
before returning. `finish_sink()` calls the destination only after structural
completion. Later failure cannot retract delivered bytes. A destination needing
backpressure must use the application's selected native scheduling capability.

`PreparedJsonWriterCapacity` separately counts writers, output bytes, retained
name bytes, name records, container depth, tree frames and boundary snapshots.
`PreparedJsonWriterPool.prepare(plan, capacity, frames)` provisions them before
admission. Its demand includes the existing Mojo tree/export adapters' separate
byte staging bank and that bank's real records, backing and control. Staging
checkout does not admit a structural writer. The legacy descriptor accepting
an existing byte pool retains one actual output slot during each admitted
writer and uses the same structural engine with its selected R scratch.

`admit_buffered`, `admit_counting` and serde-compatible counting/buffered modes
share the prepared structural engine. `with_admission(Admission[1])` accepts
Slots units and retains the actual work charge through writer/output retirement.
`finish_prepared()` returns `PreparedJsonOutput`, retaining the original writer
slot and quota while its immutable bytes escape. Boundary token/snapshot
scarcity retains the `WriterBoundaries` category; physical frame/name/output
scarcity remains a memory issue. Logical byte/depth limits are independent.
Selected `PreparedIssueMemory` supplies retained duplicate names and paths.

`reserve_sink[S](policy)` admits writer/token storage, the concrete sink frame
and optional work quota before returning a reservation. `publish(sink)` installs
it without further admission. `admit_sink` preserves the original uncalled
factory in its typed refusal tuple if admission fails. Prepared sink completion
uses the same checked state and synchronous destination contract.

The effect bridge in `effect.schema.effect` has separate decode/encode environment
roles. Canonical `into_effect` requires `HasMemory` and preserves the unconfigured
`None` context path; `into_effect_configured` explicitly selects `HasSchemaPolicy`
policy/issue capabilities. Supplied contexts remain shared through contextual
directions. `decode` and `encode`
consume one owned input after run admission; repeated execution reports the
consumed-input defect. `decode_with` and `encode_with` retain an owned factory
that supplies a fresh input per run. Factory retention uses the same complete
capture guard as ordinary Effect leaves. Checked factory failures remain typed,
and physical failures retain the raw refusal channel.

`native_array` and `native_map` in
[native_collections.mojo](../effect/schema/native_collections.mojo) compose
ordinary owned element effects through caller-selected representations. Arrays
return `PreparedValues[A]` funded for their actual invocation width; maps return
sorted R-owned `OwnedObjectValue[A]` entries with `SchemaString` keys. These are
ordinary owners, independent of startup-prepared array/object pools. The
`OrdinaryJsonRepresentation` adapter uses `JsonParser` and growing document
assembly in selected memory. These collections implement genuine `RawCodec`
callbacks, so configured policies, refinement, environment provision and boxed
recursive construction use the same collection graph without repeating its
public traversal boundary.

Width and duplicate checks precede child effects. Decode uses the child's D;
encode, validation and genuine direct writing use its E. First-error and bounded
accumulation share the invocation issue budget, including composite issue nodes.
Resource failures stop accumulation. Defects, interruption, refusals, provider
failures and compound cleanup exits retain their whole existing Effect channels.
Child decode/encode/validation issues receive relative index or field paths.
Direct writers remain sequential, stop at their first failure and validate the
original writer boundary after closing their one array/object value. The
workflow's native string examples require only `HasMemory` and retain move-only
payloads without cloning them. Separate
[collection workflow source](../examples/schema_collections_workflow.mojo)
shows explicitly selected collection resources.

`domain_optional` and `domain_nullable` preserve the `DomainCodecProtocol`
application error type and D/E roles. Optional absence is distinct from encoded
null and bypasses payload callbacks in every direction. Nullable decoding checks
the caller's borrowed null predicate first; its null factory runs only for absent
encoding, and absent validation replays neither direction.
`domain_sequence` and `domain_map` share the ordinary collection graph and
R-grown owners. Representation failures use the supplied decode/encode issue
mappers separately. Element domain errors and complete non-success exits remain
unchanged and stop the sequence; they are not classified as schema accumulation
input. No writer witness is inferred by mapping schema failures into a domain.
The source is in [domain_options.mojo](../effect/schema/codec_parts/domain_options.mojo)
and [domain_collections.mojo](../effect/schema/codec_parts/domain_collections.mojo).

Record construction uses typed property getters and nested owned field tuples.
`RecordBuilder[T]` / `PreparedRecordBuilder[T]` provide named required,
optional and defaulted fields. `RecordResources.ordinary(memory, policy)` funds
actual R-grown names, values and diagnostics without requiring unrelated fixed
parser banks. `NativeRecordBuilder` accepts a caller representation;
`PreparedEffectRecordBuilder` retains the explicitly selected prepared field
resources. Native records supply genuine raw callbacks. Their public contextual
directions admit the standard raw-callback boundary descriptor from the call's
construction memory and preserve its physical refusal; raw directions use the
same record operation directly. See
[records/pure.mojo](../effect/schema/records/pure.mojo) and
[records/native_builder.mojo](../effect/schema/records/native_builder.mojo).

The declaration factory equivalent lives in
[derive/record.mojo](../effect/schema/derive/record.mojo) and
[derive/enum.mojo](../effect/schema/derive/enum.mojo). Record factories reflect
real named fields and require explicit field codecs and the declaration's owned
construction bridge. Enum declarations implement `EffectJsonSchemaEnum` with
one owned standard `Variant` field. Duplicate declared arm types are rejected
at compile time. `EnumSchemaBuilder.new(tag_field,
content_field, error_context, memory)` requires explicit wire-field names;
`.variant[tag](codec)` selects an explicit payload codec and generates the real
borrowed projection and owned constructor. Named payloads use the record factory. A
transparent `.tuple_variant[tag, Case](codec)` maps a distinct one-field
`EffectJsonSchemaTuple` case to its explicitly selected child codec. Thus two
nominal cases can carry the same scalar type with different tags while their
content stays scalar. The adapter retains the child AST and borrows the actual
reflected field for encoding, validation, direct writing and genuine child
equality; it introduces no additional traversal visit.
`.unit[tag, UnitPayload]()` supplies the source-required null codec for a distinct
zero-field `EffectJsonSchemaUnit` payload. Typed builder stages preserve genuine
child validator/writer roles, and `finish(policy)` requires every declared arm.
All checked factory phases decorate construction errors with the supplied
context; later value traversal retains normal schema issues. No field codec or
wire tag is inferred. Ordinary factory construction and output use selected
R-backed storage without unrelated prepared parser banks. See the
[derivation workflow source](../examples/schema_derive_workflow.mojo).

`Schema[A, E]` in [decoder.mojo](../effect/schema/decoder.mojo) is a reusable pure
decoding description distinct from `EffectSchema` and the bidirectional codec
family. Its decoder returns `Outcome`; option-decoder construction invokes
`on_invalid` only for absence. `decode` and `parse` create lazy reusable Effects;
parsing retains `SchemaString` and calls the syntax mapper only for parser syntax
failure. Physical storage follows the typed `EffectConstruction` capacity
policy. See the [decoder workflow](../examples/schema_decoder_workflow.mojo).

`recursive_codec` and `recursive_codec_named` build effectful fixed points using
`BoxedCodec[A, Encoded, D, E]`. The builder receives a weak placeholder; its
early decode/encode calls fail with `InvalidDefinition`, validation with
`MissingValidator`, and writing with `UnsupportedRepresentation`. A successful
build publishes its body once. The returned codec retains that body strongly,
forwards raw callbacks without an extra visit, and preserves the body’s genuine
validator, writer and borrowed default-validator roles. An escaped placeholder
ceases to resolve after the final strong owner retires. Construction and name
owners use the explicitly selected memory. The permanent
[recursive effect fixture](../tests/schema/recursive_effect.mojo) contains early,
live and expired-generation cases; compiler evidence does not establish their
runtime outcomes.

The AST/export implementation is in [ast.mojo](../effect/schema/ast.mojo) and
[json_schema.mojo](../effect/schema/json_schema.mojo). Structural output is in
[owned_writer.mojo](../effect/schema/owned_writer.mojo),
[writer_state.mojo](../effect/schema/writer_state.mojo) and
[prepared_writer.mojo](../effect/schema/prepared_writer.mojo); existing
transactional tree adapters remain in [writer.mojo](../effect/schema/writer.mojo).
The approved byte-owner transfer is in
[encoding/owned.mojo](../effect/encoding/owned.mojo).

Compile-only consumers directly call concrete APIs from `main`, rather than
only retaining function values. They cover ordinary and prepared structural
writing, native sink reservation/factory admission, boundaries, quota, scalar
and collection workflows, Effect recipe construction and JSON Schema export.
Compilation is not runtime qualification or whole-program allocation proof.
The whole-program R-backed allocation requirement remains binding beyond the
individual capacity tables. No test, example, harness or produced binary may
execute while the global execution gate remains closed. Historical execution
results do not qualify current source.

These consumers built and linked with the package Pixi compiler at `-O0`,
including separate AST and JSON Schema source builds and static owned-capture
specializations. The latest native/domain, deferred-name timing and ownership
consumers had no diagnostics. Domain coverage includes optional/nullable
absence/presence, all three sequence/map directions, move-only application
errors and distinct decode/encode environments. Earlier scalar/writer checks
reported existing unused-assignment warnings. The permanent effectful-recursion
fixture also builds and links at standard `-O0`, including all eight directions,
early calls, live backedges, context-budget accounting, weak expiry and genuine
borrowed-default forwarding. It reports existing unused-assignment warnings in
the shared direction/effect helpers. Exact temporary consumers,
editing backups and outputs were removed after recording these results.
Declaration-bound enum consumers also built and linked at standard `-O0`: real
Variant projection/construction, ordinary scalar payload directions and distinct
automatically lowered unit variants. Transparent tuple lowering compiled two
distinct nominal cases with the same scalar payload, all value directions,
direct writing and genuine child equality. Duplicate declared arm types were
rejected by the exact compile-time diagnostic. The existing variants fixture compiled
after the ordinary/prepared parser separation. These checks reported the
existing scalar unused-assignment warning; they establish no runtime outcome.
No produced binary was executed.
