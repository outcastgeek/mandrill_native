# Native system time and UTC milliseconds

The missing conversion reference is `UtcMillis.from_system_time` and
`UtcMillis.to_system_time` in the current `crates/effect/src/duration.rs` at
revision `41818eeb0383b601f06a63f1ebec79febf1f88c9`. That source already defines
WallClock as a capability trait and provides TestWallClock. Mojo already has
those corresponding roles; this slice does not require a new concrete
HostWallClock class or a new clock provider.

`effect.time.duration.SystemTime` aliases the pinned upstream
`std.time.time._CTimeSpec` value type. Its two fields, `tv_sec` and `tv_nsec`, are
native Int seconds and nanoseconds. Effect reuses that record rather than
creating a separate ABI or making a new foreign call. The exact dependency is
[Modular time.mojo at ef5ce7a4dd1523b7e3beaac244717a7fe64527dd](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/stdlib/std/time/time.mojo#L37-L43).
This is an upstream private type, so its spelling and representation remain a
pinned dependency boundary, not a promise of a stable upstream public API.

For conversion, the record must describe signed seconds from the Unix epoch
plus canonical nanoseconds in `[0,1_000_000_000)`. The alias does not read the
clock or establish an epoch automatically. A monotonic counter value is not a
UTC instant merely because it fits that record.

`UtcMillis.from_system_time(value)` rejects noncanonical nanoseconds with
`TimeError.OutOfRange`. It rejects fractional milliseconds with
`TimeError.SubmillisecondPrecision`; it never silently truncates or rounds them.
The calculation widens seconds and subsecond milliseconds to Int128 before
multiplication/addition, then checks the final signed Int64 millisecond range.
It does not use the upstream record's Int nanosecond-total convenience method.

`UtcMillis.to_system_time()` splits the signed millisecond value into seconds
and nonnegative subsecond nanoseconds. Negative instants use a canonical signed
seconds representation: -1 millisecond becomes -1 second plus 999,000,000
nanoseconds; -1,001 milliseconds becomes -2 seconds plus 999,000,000 nanoseconds.
The negative remainder correction works without negating the original Int64,
including its minimum value. Native Int field narrowing is checked before
constructing the record and can return OutOfRange where the host field range
cannot represent the timestamp. There is no floating-point conversion.

Both conversions operate on inline values and allocate no storage. They neither
create a timer, read a host clock, start a task nor change the application's
provider selection. Existing `Deadline` operations continue using UtcMillis.
A wall-clock Effect uses `wall_now` through the caller's `HasWallClock` R;
TestWallClock retains its existing application-prepared atomic state. Those
Effect construction and provider storage obligations remain distinct from the
allocation-free numeric conversion itself.

Current qualification is source and compile-only work. Runtime tests, examples
and probes remain deferred by the whole-plan gate. Compiler acceptance can check
actual conversion consumers and field types; source arithmetic reasoning does
not claim host-clock execution, every target's runtime representation or stock
SDK qualification. Schedule changes and the broader clock surface are outside
this focused conversion change.
