# Console

`effect.services.console` supplies the Rust Console family: `ConsoleChannel`,
`Console`, `HasConsole`, `ConsoleOutput`, `StandardConsole`, `PreparedConsole`,
`PreparedConsoleError` and the cold `console_write` Effect constructor.

An application selects its provider through `HasConsole.ConsoleType` and
`console(ref self)`. `Console.write` borrows UTF-8 text through delivery and
raises `Defect` on output failure. `console_write[E,R,on_memory]` owns either a
`String` or `SharedPreparedBytes`, selects the provider from the running `R`,
and preserves output defects as defects until the runner's failure policy.
Repeated runs reuse the retained message. The existing `prepared[factory]()`
DSL entry composes a factory returning this Effect without a separate console
execution path.

`ConsoleOutput(controls)` requires explicit application-selected
`PreparedMemory`. Construction admits one shared mutex record. `StandardConsole(output)` consumes
a retained handle to that service; distinct providers constructed from
`output.try_clone()` share synchronization and admission. Each write
admits a `String` diagnostic reservation before formatting or output; refusal
raises a memory-bearing defect and writes nothing. Output failure initializes
that reservation with the stock `IOError` diagnostic and retains it in an
external-I/O defect without a second admission. Successful output retires the
unused reservation. The ordinary diagnostic's `String` formatting uses stock
Mojo string storage; its retained control ownership is explicitly admitted.

`write` and `write_fmt` append one newline, retry short writes, and use the
selected stock stdout or stderr descriptor. They neither duplicate nor close
the descriptor. `try_clone()` shares the output service mutex and diagnostic storage;
all aliases serialize the complete formatted line and newline. All providers sharing the application's standard-stream capability use the
same `ConsoleOutput` service. Synchronization covers the selected service
and its retained providers.

`PreparedConsole.prepare(slots, backing, controls, bytes_per_message)` creates
reusable regional staging buffers. `storage_bytes(slots, bytes_per_message)`
reports the matching standalone message-cell, byte-backing and inventory
control demand, including their layout overhead; a containing `MemoryPlan`
and differently shaped regions must be budgeted separately. Slots are
positive; byte capacity may be zero. A zero-capacity message accepts empty
text and refuses nonempty text. `try_clone()` shares the original capacity.

`write_fmt` accepts a `Writable` value, including a t-string, or a synchronous
callback taking `mut PreparedText` and raising `ConsoleFormatError`. Checkout
precedes the formatter. Sticky bounded-write failures remain observable even
when a formatter ignores them; the first memory refusal takes precedence over
a subsequent formatter error. Invalid UTF-8 bytes are rejected before delivery.
`PreparedConsoleError.memory()`, `.formatter()` and the borrowed `.output()`
retain the distinct memory, formatting and output causes. Formatting and
staging failures skip the provider; all paths retire the message slot.

Build the consumer artifact and run the focused fixture:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml package
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -I dist/mojo mpkgs/effect/tests/console/runtime.mojo
```

The fixture exercises both formatting forms, physical saturation and reuse,
formatter refusal, memory-error precedence, invalid UTF-8, empty buffers,
selected output errors, lazy repeated Effect delivery with both owned message
forms, stock standard streams, shared provider retention and pre-output
diagnostic admission refusal.
