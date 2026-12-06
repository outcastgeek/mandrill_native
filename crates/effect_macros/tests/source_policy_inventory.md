# Production literal contract inventory

`source_policy_inventory.txt` records the exact multiset of source literals
reported by `source_policy.rs`. The test rejects any addition, removal or
changed count until this inventory is reviewed again. It is not a license to
introduce fixed runtime policies.

The reviewed integers are structural zero/one boundaries, indexing steps,
nonzero initial sequence values, protocol tag discriminants, UTF-8 and
length-prefix encoding dimensions, civil calendar field ranges, or exact SI
conversions. In particular, the `cron.rs` values describe seconds/minutes,
hours, days, months and weekdays; `duration.rs` and `rate_limiter.rs` use
exact nanoseconds per millisecond; `schema_binary/internal.rs` uses declared
binary tags and width limits. The `descriptor_expand.rs` zero index removes
the first checked handler when constructing a nonempty protocol. None selects
a default worker count, retry
budget, queue capacity, timeout, or scheduler quantum.

The EventLog `1` values advance a journal sequence by one entry when
validating a read or commit receipt. The transactional PubSub `1` places a
lagged subscriber immediately before the first retained sequence so its next
read can resume there. These are sequence arithmetic, not runtime policy.
The EventLog `0` values represent the cursor of an empty journal stream.

The reviewed strings and character literals are JSON/JSON Schema vocabulary,
wire field names or operation tags, parser grammar characters, Rust macro
field names and diagnostics, or typed defect labels. These are protocol or
presentation identities, not environment selectors or implicit policies.
The regex punctuation in `json_schema.rs` is escaped by the exporter; the
NDJSON characters are JSON line framing. Decimal sign, separator, zero and
empty-string literals are the exact base-ten grammar and canonical form.
`decimal_syntax` and `stable_key_encoding` are typed schema issue identities;
the empty-handler macro strings diagnose a protocol with no typed handlers.
The event-group diagnostic rejects a registry with no typed event definition.
The entity macro's `policy` field selects construction of a complete
dispatcher; its diagnostic rejects simultaneous construction and registration
forms.
A new format tag, schema keyword, or diagnostic still changes the inventory
and requires review.

Runtime capacities, attempts, leases, parse and representation budgets,
retention, clock policies, and concurrency limits remain caller-supplied
typed values or provider capabilities.

## Semantic roles

- `effect_app/src/input_memory.rs`: one prepared issue owner and one prepared
  writer owner per input plan. Each count appears in both sizing and allocation.
- `effect_app/src/managed.rs`: the authority tuple's first field supplies the
  capacity error mapper. Each startup reservation holds one owner, and the
  admission array has one entry for each of the three providers. Each admitted
  run can hold its previous input error while reserving space for the retry's
  error, so both are charged. The two strings render typed startup failures.
- `effect_macros/src/callback_expand.rs`: new strings select macro operations,
  name their syntax fields, form a storage-aware method name, or report
  invalid syntax. The integer changes are callback arities and tuple positions.
- `effect_macros/src/environment_expand.rs`: capability names and the associated
  trait, type, and crate identities select generated environment projections.
  The diagnostic text describes invalid capability declarations.
- `effect_macros/src/extension_identity.rs`, `extension_otel.rs`,
  `extension_server.rs`, `extension_sql.rs`, and `extension_web.rs`: the
  macro modes and fields select exported operations. The numeric values describe
  syntax arities, field positions, and single-item checks. SQL punctuation
  separates the row-step capacity declaration and projection fields. An empty
  mode name records the absence of an explicit mode where the parser supports
  that case. Identity's generated input bindings now include their position.
  Web retains one occurrence of each localization field in its parser.
- `effect_macros/src/ownership_expand.rs` and `restricted_expand.rs`: the
  fields identify resource, storage, and workflow operations. The numeric
  values are callback parameter counts.
- The remaining macro inventory changes cover parser keywords, derive attributes,
  diagnostics, and hygienic identifiers. Codec arities, parser tuple positions,
  and the one-field tuple-schema check describe syntax. The generated storage and
  descriptor diagnostics require caller-supplied authority.
- `schema/exact_number.rs`: zero/one identities, decimal radix ten, decimal sign,
  decimal point and exponent grammar. These implement exact arithmetic; digit
  and expansion limits come from the caller. The constraint strings are JSON
  Schema vocabulary and the checked-number schema annotation.
- `schema/json_constraints.rs`: end-of-input adds one simulation position;
  regex compilation and execution bounds remain caller supplied. UUID lengths,
  hyphen offsets, hexadecimal radix, version nibble four and variant nibble
  range eight through eleven follow RFC 9562's textual version-four layout.
  Alternative indices, empty collections and unique-item comparisons are
  structural. Constraint names are JSON Schema keywords or typed issue labels.
- `schema/internal/parser.rs` and `schema/json_writer.rs`: JSON punctuation,
  whitespace, escapes, control-character boundary U+001F and scalar literals
  are JSON grammar. Zero/one counters describe empty containers and one emitted
  value; UTF-8 scratch storage follows `size_of::<char>()`. No literal sets a
  byte, collection or nesting policy.
- `schema/internal/parser/prepared/{projection,skipped}.rs`: projection matches
  JSON container punctuation and follows one child level at a time. The skip
  parser consumes JSON keywords, number and escape grammar, and rejects
  unescaped bytes through U+001F. Its offsets, escape widths, and consumed-byte
  counts describe that grammar. The syntax diagnostic reports the current input
  offset. The caller still supplies the resource limits.
- The runtime entries from the original V04 report cover interpreter and
  allocator state tags, empty counters and buffers, one retained control or
  release token, and exact callback tuple positions. Provider retirement counts
  its two owners. PubSub's two extra retirement positions cover history and
  deferred payload release. The process allocator's 4096-byte alignment is its
  supported layout limit. Its activation diagnostic renders a typed error.
- `schema/parse_context.rs`, `schema/native_codec.rs` and `schema/domain_codec.rs`:
  traversal starts at one root, counters start at zero, and a single issue is
  returned directly. Each resource bound is supplied through a typed policy.
  `direct_json_writer` identifies an unavailable representation witness.
- `schema/schema_ast.rs` and `schema/enum_builder.rs`: `discriminant` names the
  immutable tagged-union annotation; it does not choose an encoded wire tag.
- `workflow/memory_workflow_engine.rs`: execution ownership begins at zero and
  advances once on acquisition of a new running body. It is a checked identity
  counter, not a retry policy or a timing quantum.
- Trace diagnostic labels show only an entry count and never annotation
  values. Cache settlement uses the existing typed missing-outcome defect
  identity if an internal outcome is absent.
- `effect_macros/schema_expand.rs`: option/attribute names are Rust macro
  grammar; remaining string sites are compile-time type/layout diagnostics.
  The expansion's empty tuple and tuple positions are structural identities.

Structural zero/one counters account for shared issue trees, schema descent,
one-value writer boundaries, alternative cardinality, prefix absence, and
uniqueness. None selects a runtime capacity, retry count, or work quota.
Constraint strings use JSON Schema keywords or typed issue vocabulary in
type-side witnesses. `direct_json_writer` names an unsupported representation;
`SharedValue` is an opaque Debug label that neither inspects nor copies payloads.
The AST guard covers production files; this rationale does not exempt files or
authorize hidden runtime policies.

The callback-block lowering inventory also records native callback arities from
zero to five, checked positional argument slots, and tuple member indices. Its
strings are macro field/mode names, typed owner/action names, hygienic local
identifier recipes, and compiler diagnostics. SQL and route character literals
check identifier separators, NUL rejection, absolute paths, and capture/query
syntax; the semicolon character separates explicit constructor modes. These
values describe Rust syntax and native API contracts and select no runtime
capacity, deadline, or provider. Moving existing tuple access into macro input
makes its member indices visible to the token inventory.

The service environment adapter preserves the native caller’s explicit environment
type at the macro boundary. Its `environment` syntax and hygienic selector name
choose no runtime policy; the callback factory still evaluates once.

## Prepared storage and compiler expansion review

- Core memory, runtime, scope and synchronization literals describe physical
  record counts, layout and range arithmetic, free-list sentinels, generation
  checks, and diagnostic text at already-checked ownership boundaries. For
  example, the cache's five frames per admitted loader cover the driver,
  completion notice, parallel context and two interpreter frames. The active
  loader count comes from the caller. Decimal and binary byte-unit factors in
  memory configuration are exact conversions. The region-name hash uses
  the FNV-1a offset basis and prime.
- Cache, resolver, pool, workflow, journal, cluster, persistence and reactivity
  counts track retained records, retries already represented by an existing
  attempt, and changes to an existing sequence or revision. Counted diagnostic
  and snapshot cells are distinct from configured active-work and retention
  capacities. Format labels name data already selected by a typed outcome.
- Prepared encoding and schema literals implement existing binary tags, JSON
  tokens and escaping, bounded traversal positions, decimal arithmetic and
  checked conversions. The UUID length, separators, and version/variant
  labels remain the existing protocol. UUID rejection constructs one typed
  constraint after validation, replacing repeated descriptions. Prepared
  syntax diagnostics reserve the larger of the input field-name width and the
  formatted byte offset with its JSON or UTF-8 diagnostic prefix. The
  application uses this demand instead of a fixed byte floor. Decimal
  integer telemetry formatting reserves the width of a `u64`, and finite
  float encoding follows the documented provider format width.
- Compiler literals name grammar fields, descriptor modes, known Cargo facade
  identities, erased-representation checks, hygienic generated identifiers and
  emitted diagnostics. The existing facade owner list moved from `expand.rs`
  to `extension_support.rs`. Arity, tuple and fixed-size generated layout
  values select positions or count known storage, while emitted capacities
  still come from the declared configuration. Application strings name
  existing sample fields, selected CLI settings and diagnostic output.

The ordinary workflow policy's custom defect for an impossible prepared-memory
refusal has no matching typed invariant in the current public defect enum.
That call and its message remain outside this reviewed inventory.

The regional WebSocket gate uses exactly one permit to preserve serialized send,
receive and close paths. Its close outcome can append at most two concrete
errors (abort and joined close); that integer is a proved cleanup bound, not a
default capacity. Prepared admission resets require both outstanding counters
to equal zero after unique ownership proves observers have retired. New socket
`memory` grammar forwards caller-selected storage; resource-use `storage` and
`execution` grammar forwards the same typed resource/scope engine.

## December 5 source reconciliation

The reviewed workspace report adds 182 sites (155 integer and 27 string
occurrences) and removes seven integer occurrences across 40 files. The
inventory update applies only that reported multiset delta; it does not replace
the scan with a newly generated baseline or exclude production files.

| Reviewed domain | Files | Added | Removed |
| --- | ---: | ---: | ---: |
| Binary composition root | 1 | 35 | 0 |
| Admission, cancellation, clock, fiber, runtime | 5 | 31 | 0 |
| Cache and cluster storage | 4 | 10 | 7 |
| Memory and diagnostic accounting | 5 | 24 | 0 |
| Parallel, schedule, scope, streams | 7 | 42 | 0 |
| HTTP and WebSocket metadata | 5 | 18 | 0 |
| Reactivity and serialization gates | 9 | 13 | 0 |
| RPC, workflow, presentation | 4 | 9 | 0 |

- `effect_app/src/main.rs` deliberately selects its binary's scope/recipe/run
  pool partitioning. These counts are policy at the composition root, not
  structural constants or library defaults. `startup_memory` reads the required
  `--program-memory-bytes`; `prepare_program_memory` deducts the complete static
  bootstrap/global-adapter objects, aligned control layout, and selected data
  backing before calculating `ROOT_PROCESS`. `ScopeFunding::prepare` provisions
  those pools from that same prepared region before activation. Insufficient
  remaining backing returns a memory error; it never raises the caller's total
  or chooses another backing. The 256-KiB static bootstrap is charged in full,
  1024 is its byte-unit conversion, and 4096 is its supported alignment contract.
  The root's zero values describe absent data/initial partitions and its indices
  select the control/data/process descriptors. Existing CLI provider-admission,
  worker, retry, and data limits remain authoritative.
- `admission.rs`, `cancellation.rs`, `clock.rs`, `fiber.rs`, and
  `internal/runtime.rs` initialize empty state, advance one active/list/commit
  position, reserve one physical node, or select one cancellation parent group.
  Their added strings diagnose exhausted/consumed internal owners, single-use
  clock delivery, single provider-permit ownership, or a poll hook violating
  its exactly-once callback contract. Fiber's `SharedExit`, `status`, and
  `outcome` strings are Debug labels. `cancellation.ordinary` is the explicitly
  constructed ordinary node's region identity, not an environment lookup.
- `cache.rs` and `cache/prepared.rs` admit one additional retained/index owner,
  advance a revision once, and diagnose a preadmitted error cell's invariant.
  Four old zero-capacity comparisons disappear in favor of fallible one-entry
  reservations. `cluster/memory_store.rs` removes its obsolete processed counter
  and inline attempt/generation increments; the prepared implementation's new
  one subtracts the last collection position when retiring claims. No cache or
  cluster attempt/retention limit changes through this reconciliation.
- `memory/{pool,storage,program}.rs` uses zero for fresh accounting/empty layouts;
  the allocator state value three records failed startup activation and
  `program.process` names its retained region. `internal/outcome.rs` counts
  omitted cleanup entries from zero, one per actual entry. `defect/utf8.rs`
  derives decimal width using radix ten and the pinned standard UTF-8 diagnostic
  wording; it provisions one registry and one cell per requested diagnostic.
  Message counts still come from the caller.
- `parallel.rs` initializes empty lists/results, moves one iterator/index
  position, and uses eight bits per byte for its initialized-result bitmap.
  Eight is not a worker count or scheduling quantum. `schedule.rs` starts its
  counter at zero and advances once; recurrence and delays remain supplied
  policies. `scope/{child,prepared,storage}.rs` uses tuple position zero,
  empty-cleanup bounds, and checked finalizer sequence increments. `stream.rs`
  gives the exact empty iterator size hint; `stream/internal/buffer.rs` handles
  a single-item batch without an intermediate collection.
- `http/{headers,request_memory}.rs` uses empty lengths/accumulators, first
  iterator positions and one-position advances; `http/body_memory.rs` adds only
  opaque Debug type labels. `websocket.rs` accesses callback tuple fields four
  and five. `websocket/metadata.rs` starts empty protocol/text collections,
  advances by one supplied protocol and returns the canonical empty string.
  Payload, protocol, header, and operation quotas remain descriptor inputs.
- `prepared_semaphore.rs` describes an empty state. Reactivity's `atom.rs` and
  `invalidation.rs`, and `synchronized_ref.rs`, use one permit for their existing
  serialized commit/order/mutation gates. `atom_ref/mutation.rs`,
  `atom_registry.rs`, `atom_registry/collections.rs`, `atom_rpc.rs`,
  `invalidation.rs`, and `query.rs` count revisions, tuple positions, shifts,
  ordinals, and one operation-control record. They add no queue/retry policy.
- `rpc/client.rs` supplies the proved empty cleanup tail of permit acquisition.
  `workflow/durable_child.rs` exposes existing callback tuple positions.
  `console.rs` renders the supplied message. `effect_tracing/src/lib.rs` uses
  zero name/annotation byte slots only in its ordinary/native metadata branch;
  it still receives the live-span bound from the caller and does not replace a
  prepared-metadata configuration.

The AST enforcement, exact occurrence comparison, generated-literal checks,
typed-defect check, and mixed production/test module negative control are
unchanged by this reconciliation.
