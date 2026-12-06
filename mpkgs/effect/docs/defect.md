# Defects

`Defect` owns exactly one cause. `DefectKind` distinguishes Custom,
CallbackPanic, and a typed `LibraryDefect`. Library identities and their stable
names are independent of presentation text. `LibraryDefect` includes all
current Rust identities and the omitted/saturated CleanupOverflow payload.

`Defect(code, StaticString)` and `static_message` remain allocation-free custom
diagnostics. `library` preserves a typed identity and its canonical static
message; its optional legacy scalar code supports existing classifiers.

`from_string` transfers an existing String into a caller-selected control
reservation. `from_io_string` takes an already admitted `Reservation[String]`:
an I/O adapter reserves custody before issuing output and freezes the actual
error text without another admission. Prepared text constructors retain
`SharedPreparedBytes` after UTF-8 validation. `message()` borrows the complete
retained text, while `memory_error()` and `utf8_error()` expose structured
facts without decoding diagnostic text.

Defects are move-only. `try_clone` checks each retained owner and leaves the
original unchanged on refusal. Consuming failure-policy callbacks and folds
receive an owned Defect, so E can retain the exact cause without another
reservation. Inspection through `visit` remains borrowed. Error mapping moves
defects unchanged, including defects in the primary and every cleanup entry.

`PreparedPanicPool.prepare(plan, config)` prepares independent diagnostic
cells, byte backing, registry, and handles inside the supplied MemoryPlan.
`demand` reports the matching partition storage and zero additional system
controls. The containing plan's root control and inter-partition padding are
separate. No overflow policy is implicit: Summary records the original byte
length and presents a static summary; Utf8Prefix retains the largest valid
UTF-8 prefix fitting the selected buffer. Zero-byte messages and zero-slot
inventories are representable.

`try_reserve` admits an exclusive writer before a callback. Nonblocking grouped
admission skips contended cells, reports Busy after contention prevents a full
group, and rolls back partial reservations after releasing the registry gate.
Captured diagnostics prevent reuse until their last checked owner retires.
Retained cells and text survive registry and plan-owner destruction.

`PreparedUtf8DiagnosticPool` preadmits complete diagnostic text using the
mathematical bound of the two standard invalid/incomplete UTF-8 forms. It
retains both the valid-prefix offset and invalid-sequence length; absence of a
length denotes an incomplete sequence. `Utf8Diagnostic.check` uses stock UTF-8
validation and records these structured facts from the original bytes.

Panic capture receives an already caught String, StaticString, non-string
payload, or borrowed text. It retires an owned payload once after capture;
borrowed capture leaves payload custody with the caller. These adapters do
not introduce a native unwind-catching runtime or convert native aborts into
catchable exceptions.
