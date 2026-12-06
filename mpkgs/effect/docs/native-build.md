# Effect package and native exports

This guide covers the Effect package under `mpkgs/effect`, its native C-ABI
entrypoint ([`native.mojo`](../native.mojo)), its matching C header
([`include/effect.h`](../include/effect.h)), and how all artifacts build through
the workspace's shared Zig build helper
([`native_build/mojo.zig`](../../../native_build/mojo.zig)).

## Choose the artifact

| Consumer | Artifact | Scope |
| --- | --- | --- |
| Mojo source importing `effect` | `dist/mojo/effect.mojoc` | The portable generic package rooted at `effect/__init__.mojo` |
| Native linker | Target-specific static archive | Concrete exported instantiations rooted at `native.mojo` |
| Native loader/linker | Target-specific shared library | The same concrete exports, linked via `zig cc` against Mojo runtime libraries |
| C / C++ native caller | [`include/effect.h`](../include/effect.h) | Public C header declaring the exported symbol(s) from `native.mojo` |

The `.mojoc` preserves the generic package for Mojo consumers, including
`Effect[A, E, R]`; the consumer selects its types and environment when compiling.
Native code is generated for the concrete types reachable from an exported
entrypoint. A native archive or shared library therefore does not provide an
open-ended C API for every possible generic instantiation.

## Role of `native.mojo` and `include/effect.h`

- **[`native.mojo`](../native.mojo)** is the concrete native entrypoint expected
  by `native_build/mojo.zig` for every registered `mojo.Library`. It instantiates
  a concrete `Effect[Int32, NativeError, NativeEnvironment]` program backed by a
  bounded `MemoryPlan` and exports the C-ABI symbol `effect_outcome_succeeded`
  (`Int32 -> Int32`, returning `1` for zero input and `0` for nonzero input or
  setup refusal). Add application-specific concrete `@export` entrypoints here
  when a native caller needs additional Effect computations.
- **[`include/effect.h`](../include/effect.h)** is the C/C++ header declaring
  `int32_t effect_outcome_succeeded(int32_t value);` for foreign callers linking
  against `libeffect.a`, `effect.lib`, `libeffect.dylib`, or `libeffect.so`. Mojo
  consumers do **not** need or include `effect.h` — they import
  `dist/mojo/effect.mojoc` directly (and
  [`tests/native/abi_consumer.mojo`](../tests/native/abi_consumer.mojo) binds
  the C symbol with `external_call`).

## Select one target

The target-name table is `default_targets` in
[`native_build/mojo.zig`](../../../native_build/mojo.zig). Each row supplies the
name, group, Mojo triple and Zig triple. Use a row's **name** (or group, or
`all`) as the selector; root [`build.zig`](../../../build.zig) registers
`effect` directly with `mojo.configure(...)` using `.use_rt_shim = false`.

From the repository root, set `EFFECT_TARGET` to the exact row name you intend
to compile (or `all` for all 11 static targets):

```sh
# Full portable Mojo package
pixi run --manifest-path mpkgs/effect/pixi.toml package

# Concrete static export(s) via native_build/mojo.zig (`libraries` step)
pixi run --manifest-path mpkgs/effect/pixi.toml build "$EFFECT_TARGET"

# Concrete shared export via native_build/mojo.zig (`shared-libraries` step)
pixi run --manifest-path mpkgs/effect/pixi.toml build-shared "$EFFECT_TARGET"

# Optional Rust regex-automata pattern backend (from root or inside mpkgs/effect)
pixi run --manifest-path mpkgs/effect/pixi.toml zig build -p dist effect-pattern-backend
pixi run --manifest-path mpkgs/effect/pixi.toml build-pattern-backend
```

The package manifest ([`mpkgs/effect/pixi.toml`](../pixi.toml)) pins Mojo
`1.3.0.dev2026120405`, matching `max-core 26.8.0.dev2026120405`, and Zig
`>=0.17.1,<0.18`. All `package`, `build`, `build-shared`, `check-native-static`,
and `check-native-shared` tasks delegate directly to root `zig build` and
[`native_build/mojo.zig`](../../../native_build/mojo.zig) without invoking a
host system compiler or linker driver.

## Native outputs and runtime linkage

With `-p dist`, outputs install under the repository's `dist/` folder:

| Target OS | Static | Shared |
| --- | --- | --- |
| macOS / Darwin | `dist/<target>/libeffect.a` | `dist/<target>/libeffect.dylib` |
| Linux | `dist/<target>/libeffect.a` | `dist/<target>/libeffect.so` |
| Windows | `dist/<target>/effect.lib` | `dist/<target>/effect.dll` |

These names come from the selected Zig target's library prefix and suffix in
[`native_build/mojo.zig`](../../../native_build/mojo.zig).

- **Static (`libraries`):** Mojo compiles `native.mojo` with `--emit object` for
  the target's Mojo triple, and Zig archives it into a static library for the
  target's Zig triple. The archive does not bundle Mojo's compiler runtime;
  final native links supply `-L$CONDA_PREFIX/lib -lKGENCompilerRTShared
  -lAsyncRTMojoBindings` (plus appropriate `-rpath`).
- **Shared (`shared-libraries`):** Uses the same `native.mojo` object and links
  it with `zig cc -target <zig_triple> -shared` against
  `-L$CONDA_PREFIX/lib -lKGENCompilerRTShared -lAsyncRTMojoBindings` with a
  relocatable `@rpath` install name / `soname`, without `csrc/mojo_rt_shim.c`.
  Runtime dependencies and loader search paths are supplied by the active Mojo
  toolchain environment; the shared library does not copy runtime dylibs into
  `dist/`.

## Verification commands

```sh
# Compile and run the Mojo-side native contract test
pixi run --manifest-path mpkgs/effect/pixi.toml test-native-contract

# Compile and link abi_consumer.mojo via `mojo build --emit object` + `zig cc`
pixi run --manifest-path mpkgs/effect/pixi.toml check-native-static macos-arm64
pixi run --manifest-path mpkgs/effect/pixi.toml check-native-shared macos-arm64
```

All 11 cross-target static archives, the `macos-arm64` shared dylib, both static
and shared `abi_consumer` runtime executions, and `test-native-contract` are
verified passing through `native_build/mojo.zig` + `zig cc` (see
[progress ledger](../../../scratch/plans/mojo-effect-core-2026-12-06/ledger.md)).
