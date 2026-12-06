# Verification tasks

Use the Effect manifest so the compiler matches the package:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml check-all-sources
pixi run --manifest-path mpkgs/effect/pixi.toml check-source tests/integration/recipe_memory.mojo
pixi run --manifest-path mpkgs/effect/pixi.toml check-integration
```

`check-sources` discovers positive test sources, compiler consumers and helper
modules. `check-examples` discovers every example, including import-only recipes.
Both emit cached objects through the Effect-local Zig build. They compile against
the generated package in `dist/mojo` and never execute consumer output.
The Pixi check tasks use `-j1`. The integration aggregate also uses a single
Zig invocation so its compiler jobs share that limit.
`check-source` retains per-file selection; the three integration consumers also
have individual named `check-integration-*` tasks.

Intentional compiler rejections use `# expected-error:` comments naming the
specific invariant diagnostic. Consecutive comments describe the next source
statement. The compiler harness discovers marked fixtures throughout `tests`,
not only `tests/compiler/fail`. A runtime test whose name resembles a compiler
rejection can declare `# compiler-expect: success`.

Diagnostic matching uses one diagnostic header or a primary diagnostic and its
attached note. Two separate notes cannot contribute unrelated location and
category matches. Where generic expansion reports the primary failure on
`main`, place the precise invariant expectation there, rather than weakening it
to `function instantiation failed`.

The whole-plan execution gate remains closed. `test` and `test-compiler` execute
consumers and are deferred until all required implementation, test and example
source is present and compiles. The default `test` aggregate includes the named
test tasks, including the formerly omitted suites; individual tasks remain
available. `--dry-run` inspects that task graph without executing it.

The visibility audit is read-only and compile-only. It records that underscored
declarations are accessible; it does not fabricate leases, mutate ownership
records or claim that Mojo enforces private fields. Temporary compiler/audit
directories are removed on success and failure.
