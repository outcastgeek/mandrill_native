# Allocation coverage

Effect uses selected R storage for allocations it controls and dependency calls
that accept that authority. When a call cannot accept R, the plan requires a
supported application-selected global route wherever the runtime permits one.
Private third-party allocation paths without such a route are documented limits;
they are outside the routing requirement. These boundaries come from the
[plan's runtime and allocator rules](../../../scratch/plans/mojo-effect-core-2026-12-06/plan.md),
not from an ownership-audit exemption.

A `SharedSlot[String]` reserves the String header, not its character allocation.
Likewise, putting a Dict or List header in a regional cell does not move its
transitive storage. Ownership and allocation policy are separate: an owning
native handle may safely retain its payload while that payload still uses a
native allocator. `UnsafeAuditedCapture` states a caller's ownership proof; it
neither redirects allocation nor provides a compiler proof for hidden borrows.

`RegionalText` addresses retained UTF-8 payloads directly. `from_text` reserves
actual byte capacity through `EncodingBytes`/`PreparedValues[UInt8]`, copies the
bytes, then shares their owning control. `from_owned` checks the writer's deferred
refusal and UTF-8, and freezes its existing regional payload without copying.
Clones retain that owner; immutable spans borrow its exact lifetime. Native
String imports remain interoperability inputs. Constructing those inputs or
explicitly materializing a native String is not made regional by the import.

| Named surface | Actual storage and boundary |
| --- | --- |
| WebSocket socket owner | `SocketHandle.native` adopts a supplied `ArcPointer[S]`; it creates no new native socket control. `regional` adopts `SharedSlot[S]`. Both retain the exact S and audit S's ownership. Transport-private storage remains the transport's boundary. |
| WebSocket payloads | `admit(frames)` snapshots unshared native bytes into actual `EncodingBytes` plus regional control, and native text into `RegionalText`. Already-shared caller-native owners and prepared receive-pool owners are retained as supplied. Raw owned native carriers remain valid interoperability values before admission. |
| Metric name/labels | Names snapshot into RegionalText. Nonempty labels snapshot canonical UTF-8 into EncodingBytes and index rows into PreparedValues, owned by a regional shared record. No Dict is retained; empty labels hold None without allocating an empty Dict. Views and lookup borrow the retained owner. |
| Trace/telemetry | Annotations is a transient native Dict description. SharedAnnotations serializes its keys/values into R-backed EncodingBytes; prepared byte owners and overlay merging retain their owners. SpanId and TelemetryText snapshot dynamic String inputs into RegionalText. Redacted annotations snapshot before backend publication using retained controls; physical refusal is preserved. |
| ConfigPath | Native List[String] is an input only. Retained segments are length-prefixed bytes in EncodingBytes plus regional control, or an existing prepared byte-pool owner. Segment views borrow that owner; clone shares it. Validation and physical refusals retain ConfigPathError. |
| Defect messages | Custom, panic, UTF-8 and library text arms retain RegionalText; existing owned/prepared byte arms remain. Borrowed text imports copy into selected storage; already regional I/O/UTF-8 text transfers without new admission. Native String convenience imports are fallible and require controls. Error kind, UTF-8 facts and non-String panic ownership remain distinct. |
| Console | Native String input snapshots RegionalText before deferred capture; the RegionalText overload transfers its owner directly. ConsoleOutput preadmits EncodingBytes metadata, then formats caught IOError through a regional writer and freezes it with from_reserved before Defect.from_io_text. Payload growth can refuse with typed memory failure; no String(error) is retained. Prepared-input UTF-8 diagnostics use the same route. Native error creation remains a dependency boundary. |
| Schema text input | EffectSchema's native String parse convenience snapshots into RegionalText before retaining deferred input. RegionalText and SharedPreparedBytes overloads retain their actual byte owners. Parsing obtains execution storage from R; snapshot failure follows the existing typed refusal mapping. |
| Pattern native bridge | R funds exact-layout native Program/Cache/Warmup wrapper backing and Mojo ownership records. regex-automata owns its internal NFA, Vec and Arc allocations. Its compiled-size/depth limits and logical cache demand are not proof that private allocations use R. |

`ProgramAllocator` provides physical raw allocation, resize and free against the
selected sealed bounded region. The application can prepare R first and activate
execution storage once after bounded bootstrap, or prepare a bounded process root
and build `MemoryPlan(backing=active_region)` inside it. Nested storage claims a
real lease from that root; it is not a second independent budget. Exhaustion does
not fall back to bootstrap or the system heap. Matching late frees follow the
original region, and refused resize preserves the original allocation.

Constructing ProgramAllocator does not select a global runtime hook.
`unsafe_install_process` pins callback authority for a caller-supplied verified
installer; it supplies no installer itself. The reviewed pinned Mojo allocator
uses fixed runtime allocation implementations and exposes no supported arbitrary
R-backed global installer. Historical executable-local interposition experiments
are evidence for those private executable paths, not a production routing claim.
See [program allocation authority](program-memory.md) for the existing explicit
API and accounting.

The current Rust reference likewise distinguishes explicit RegionAllocator
clients from the executable's selected `#[global_allocator]` ProgramAllocator.
Its pattern-cache demand explicitly separates region records from native cache
arrays, temporary NFA storage, Arc headers and allocator rounding. Archive size
or a count of foreign calls does not establish allocation coverage. The retained
pattern adapter has no proven upstream caller-allocator route for those internals;
this dependency limit does not require an engine rewrite or a qualification gate.

This is a bounded reconciliation of the named review findings, not the whole
crate reuse audit. Source/compiler evidence and runtime evidence remain separate.
No tests, examples, probes or hardware consumers execute during the closed
whole-plan gate. Final compiler and verification status belongs to the parent
record; this document makes no whole-goal allocation closure claim.
