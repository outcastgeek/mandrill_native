# Encoding

The current Rust Encoding family comprises byte ownership, frames, NDJSON and
schema binary. The implementation uses application-selected prepared storage.

`effect.encoding.bytes.PreparedBytePool` admits byte buffers at startup.
`checkout()` returns move-only `PreparedBytes`; dropping it returns the slot.
`share(controls)` admits a shared ownership record and returns immutable
`SharedPreparedBytes`. Shared data survives pool closure until its last owner
retires. Mutable initialized-prefix operations include append, extend, truncate,
get, set and transactional `replace_range`. Admission, range and capacity errors
are typed `MemoryError`; replacement refusal preserves the original bytes.

`effect.encoding.frame` implements Rust's version-1 frame header (one version
octet and a big-endian u64 payload length). Prepared incremental decoding admits
the result batch before consuming input. Failure at that boundary is retryable;
mid-input failure poisons the decoder and retains completed results in the typed
failure. Empty frames consume no payload slot. `finish` reports exact truncation.

`effect.encoding.ndjson` implements bounded LF/CRLF lines, explicit blank-line
policy and explicit final unterminated-line policy. Completed-prefix ownership,
physical refusal and poisoned-state behavior follow the same prepared batch
boundary. `effect.encoding.ndjson_encode.encode_prepared_ndjson_into` admits a
temporary schema-writer record, checks the JSON line budget excluding LF, then
preflights the complete destination append. Both LF and accept-CRLF input policies
emit LF. Framing, physical memory and schema failures retain distinct typed causes;
every refusal preserves the destination prefix.

`FrameParts` retains separate header/payload segments and can materialize them
into growing `EncodingBytes`. Ordinary `FrameDecoder`, `NdjsonDecoder` and
`encode_ndjson` also use growing storage from the supplied `PreparedMemory`.
The ordinary `encode_ndjson(value, policy, memory)` route grows its traversal
scratch from R and does not require a prepared writer pool. Serialization checks
whole text/escape/number chunks, retaining the pinned serializer's observed line
length. The overload accepting a writer/context selects those extra policies.
Their result vectors have no fixed logical count limit. Prepared decoders accept
runtime-sized `PreparedJsonArrayPool[PreparedBytes]` inventories; publication
retains the actual vector and its separately admitted destruction frame.
NDJSON processes complete input segments at each LF, preserving the Rust
observed-length and physical-refusal facts. A CRLF allowance overflow is a push
failure, rather than a different policy-construction rule.

`effect.encoding.schema_binary` implements iterative format-1 payload traversal
for primitives, Any, literals, sequences, tuples, objects, unions, references
and constraint/representation wrappers. Header and payload failures preserve the
destination prefix. Ordinary JSON objects follow sorted-key order; managed
documents retain input order. Float text uses stock shortest digits with the
pinned serializer's fixed/exponent notation conventions. Encoding limits and
actual memory refusal remain separate errors.
`BinaryIdentity.new(name_span, version, memory)` retains an ordinary name through
R-backed growing bytes; construction from immutable prepared bytes is also
available. `decode_json(input, memory)` grows document nodes and text from R,
publishes an immutable owner, and sorts ordinary object keys. Managed decode
retains its independently selected parser pool and admission policy.

`PreparedBinaryTraversalPool` supplies actual continuation slots.
`PreparedBinaryUnionPool` admits all of an operation's real diagnostic array
builders before typed encoder work. Successful alternatives return builders;
published ordered failures retain their physical arrays. Last-owner retirement
clears nested payloads outside the stock lock before returning pooled storage.
The demand methods report the Mojo storage geometry, including owner frames;
callers supply the regions and backing explicitly.

`PreparedBinaryCodec[C, F].new_mapped` binds a genuine `PreparedCodec` and an owned
error-mapping callback to `PreparedBinaryCodecResources`. Its cold directions
take an explicit `EffectConstruction` selected by the application. Encode admits
bytes, traversal and the union bank before invoking the wrapped encoder. Decode
admits its document before inspecting input. The wrapped codec selects the common
root error family; the caller's independent construction-capacity mapper still
handles graph construction. The `new` form preserves `BinaryError` directly.

Binary diagnostics retain typed index/field paths and field-name details.
`SchemaBinary.with_issue_memory` selects actual path, text and issue-record
inventories through `schema.issue_memory.PreparedIssueMemory`; this dependency
currently supports the binary diagnostic operations. It does not establish the
remaining Schema family's child-tree/match-list API coverage.

`SchemaBinary.effect_codec(codec, memory)` returns `BinaryEffectCodec`, with
`decode_once`, `encode_once` and `validate_once` using the wrapped codec's
independent directional environments. Inputs move into cold one-shot effects.
The bridge uses the ordinary error map: it maps primary and ordered cleanup
schema errors into `BinaryError` while preserving defects, interruption,
provider failures and runtime refusal. No finite cleanup bound is imposed on the
ordinary route. Genuine independent validation delegates to the wrapped codec;
a missing validator remains a typed failure.

The focused consumer covers ordinary/prepared typed directions, exact AST
identity, cold mapped codecs, complete unknown-length cleanup mapping, real
inventory exhaustion and recovery, immutable retained output, growing ordinary
JSON ownership, and numeric wire roundtrips. All five existing Encoding fixtures
pass against a fresh whole-package `effect.mojoc` from an isolated directory
containing only the artifact and copied fixtures, with no source include path.
The eight existing Schema dependency fixtures also pass after the document and
writer changes. These results use the pinned host toolchain; they do not claim
execution on another operating system or target.

Run the existing focused suite:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -I mpkgs/effect -I mpkgs/effect/tests/encoding mpkgs/effect/tests/encoding/run.mojo
```

The suite checks startup byte admission, saturation and reuse, retained shared
output, transactional replacement, exact wire bytes, fragmented input,
pre-consumption retry, completed-prefix ownership and poison behavior.
