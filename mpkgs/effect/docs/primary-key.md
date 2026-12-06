# Stable keys

`effect.data.primary_key` translates the current Rust `primary_key.rs` canonical
version-1 encoding. `KeyDomain.TAG` is compile-time text; its encoded octets are
folded at compile time. A `KeyNamespace[D]` validates UTF-8 and rejects Unicode
White_Space-only names. Domain and namespace validation matches Rust's constructor;
`from_encoded` follows Rust's decoder, which requires a nonempty UTF-8 namespace
without applying constructor trimming. `name()` returns an owner-tied UTF-8
`StringSpan`; `name_bytes()` exposes the same octets.

`StableKey[D].new(namespace, parts, memory)` reads `KeyParts` immediately and
writes version, length-prefixed domain/namespace, segment count and tagged
segments. Text is UTF-8, binary remains uninterpreted, and unsigned values are
network-order u64. `KeySegments` supplies bounded borrowed parts; `KeySegment`
and `OwnedKeySegments` supply counted prepared owners; `PreparedKeySegments`
uses the shared runtime-capacity `PreparedValues` buffer for a runtime-length
owned collection. Custom `KeyParts` validates through its fallible
`segment_count() raises KeyError` once before output admission; its original
consumer error is preserved. Remaining scalar accessors inspect immutable
parts without a system vector and stay consistent through the encoding call.
Direct ordinary and prepared constructors also accept `String`, `StringSpan`,
`UInt64`, byte spans, byte arrays and `List[UInt8]`. These route to the same
canonical algorithm; callers need no wrapper for a primitive key.

`StableKey[D].from_encoded(bytes, memory)` validates before admitting its byte
buffer and counted owner. `from_bytes(owner)` validates an existing counted byte
owner without copying. Keys implement standard `Equatable`/`Hashable` and
`EncodedValue`; equality uses exact canonical bytes, while hashing feeds the
selected standard-library Hasher. Hash values are not serialized identity.
`try_clone` is fallible; `as_bytes` borrows the key owner; `into_bytes` transfers
it. Domain types remain distinct even when two encodings have equal bytes.

`PreparedKeyError` retains either `KeyError` or the original `MemoryError`.
`PreparedKeyPool` reuses `PreparedBytePool`: payload cells are initialized at
startup, counted output control is reserved before byte writing, and a key keeps
its cell occupied through the last alias. No key result becomes visible until
canonical validation succeeds. Pool close retires idle cells and live keys keep
their actual occupied storage. `PreparedStableKey[D].from_encoded(owner)`
validates and consumes existing `SharedPreparedBytes` without allocating or
copying. `PreparedKeyPool.storage_bytes(count, bytes_per_key, alignment)` checks
the matching physical cell, backing and combined control-region demand,
including native metadata/alignment. The count is nonzero. A logical zero-byte
output pool is valid and returns `ValueTooLarge` with capacity zero on encoding;
one native byte backs each otherwise empty cell. Explicit caller regions with
different geometry need their actual corresponding layout demand.

The Mojo scalar-accessor `KeyParts` protocol replaces Rust's temporary
`Result<Vec<KeySegment>,KeyError>`: both permit consumer validation failure
before encoding and the same owned, borrowed, or runtime-length segments. Rust
`Arc` cloning maps to fallible counted-owner `try_clone`. Native positive `Int`
limits apply to physical sizes and counts; no encoded length is truncated into
that type. The decoder checks unsigned word overflow before converting a
validated in-range span length.

Public Rust reconciliation:

| Rust functionality | Mojo public counterpart |
| --- | --- |
| `KeyDomain::TAG` | `KeyDomain.TAG`, compile-time UTF-8 metadata |
| `KeyNamespace::new/name/clone` | Text/byte constructors, `name()`/`name_bytes()`, `try_clone()` |
| Owned/borrowed `KeySegment` values | `KeySegment`, `KeySegmentRef`, fixed or runtime-owned segment collections |
| `KeyParts::key_segments`, primitive implementations | Fallible validation plus immutable accessors; direct text/unsigned/binary overloads |
| `StableKey::new/from_encoded/as_bytes/into_bytes/clone` | Matching canonical constructors, owned transfer/borrow, `try_clone()` |
| `StableKey` and `PreparedStableKey` equality/hash/debug | `Equatable`, standard `Hashable`, `Writable` domain-and-byte diagnostics |
| `PreparedKeyPool::storage_bytes/prepare/try_clone/encode` | Checked planner, region/backing/control constructor, `try_clone()`, `encode()` |
| `PreparedStableKey::from_encoded/try_clone/as_bytes/into_bytes` | Consuming validated prepared-owner constructor and corresponding owner methods |

Ordinary key construction also takes explicit prepared memory. Thus physical
refusal retains its original `MemoryError` in `PreparedKeyError.Memory`, rather
than allocating an ambient vector and collapsing its allocation failure to
`KeyError.AllocationFailed`. Consumer `KeyError` values remain unchanged in the
validation arm. The wire format and domain distinctions are shared by both
ordinary and prepared results.

Focused source consumers:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -I mpkgs/effect mpkgs/effect/tests/primary_key/runtime.mojo
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -I mpkgs/effect mpkgs/effect/tests/primary_key/prepared.mojo
```

The canonical vector contains text, binary and unsigned segments; it is checked
against literal Rust-format bytes. Fixtures also check ownership transfer,
Unicode-empty validation, wrong domain/version/UTF-8, real typed physical refusal,
rollback, direct primitive parity, consumer error before admission,
checked storage planning, zero-copy prepared decoding, logical zero capacity,
and reuse after the final output alias retires. The compiler pass/fail pairs
`key_domain.mojo` and `key_bytes_escape.mojo` preserve typed domains and reject
an escaping borrowed byte view.
