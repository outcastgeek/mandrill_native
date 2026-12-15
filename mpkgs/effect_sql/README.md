# `mpkgs/effect_sql` — Bounded-Memory Regional SQL for Mojo 1.3

`mpkgs/effect_sql` bridges the untouched [`crates/effect_sql`](../../crates/effect_sql) + `sqlx_turso` engine into Mojo 1.3 with **zero HTTP/Axum/ASGI dependencies** (importing `effect` ONLY) and **zero hardcoded default capacities**.

## Architecture

- **Consumer-owned dedicated `Region[SqlSegment]`**: Every regional SQL structure is carved strictly out of the consumer's `Region[SqlSegment]` across **7 physically disjoint Rust `RegionId` partitions**:
  1. `sql.meta` — control slab, connection pool handles, panic slots (`PreparedPanicPool`)
  2. `sql.sessions` — pooled `NativeSession`s and nested transaction/savepoint frames (`PreparedSqlSessionPool`)
  3. `sql.row_lanes` — zero-copy `TursoRow` slabs (`PreparedSqlRowLanes` / `PreparedTursoRowsPool`)
  4. `sql.statements` — staged SQL strings and typed parameter bindings (`PreparedSqlStatementPool`)
  5. `sql.batches` — staged multi-statement transaction batches (`PreparedSqlBatchPool`)
  6. `sql.rows` — bounded materialized query outputs (`PreparedSqlRowsPool`)
  7. `sql.cleanup` — transaction/session rollback & cleanup failure buffers (`PreparedCleanupPool`)
- **Zero duplicate Tokio pools**: `SqlClient.open` accepts an injected `SharedTokioRuntime` backed either by a standalone `SqlTokioRuntime` (`mojo_bridge_tokio_create`) or by a shared handle cloned from `AsgiTokioRuntime.shared_tokio_handle()`.
- **Shared `SqlKernel` pointer**: Exposes both Rust `SqlBridgeClient::{kernel, client}` and C-ABI `effect_sql_client_kernel_ptr` / `effect_sql_client_ptr` so sibling packages (`effect_server_identity`, `effect_server_web`) share the exact same `SqlKernel` with zero extra FFI round-trips.
- **Native memory honesty (`validate_native_memory`)**: Opening Turso requires explicit `SqlConnectOptions.acknowledge_native_turso_memory = True`, acknowledging that Turso's native VDBE/parser/page-cache/SDK allocations live outside the 7 regional SQL partitions. Passing `False` refuses with `SqlError.NativeMemoryUnacknowledged` and leaves `0` active bytes.
- **Compile-time & linear Mojo 1.3 safety**:
  - `StaticIdentifier[Name]` validates non-empty, NUL-free SQL identifiers and dot segments at `comptime`.
  - `StaticInsert[Table, Cols]` and `StaticUpdate[Table, Cols]` reject duplicate columns at `comptime`, and `StaticUpdate.build` requires an explicit `SqlPredicate` `WHERE` clause by type.
  - `OneShotStatement` and `SqlBatch` are affine move-only (`Movable`, not `Copyable`).
  - `SqlTransaction` (`commit`/`rollback`) and `SqlSavepoint` (`release`/`rollback_to`) consume `deinit self` linearly and preserve `SqlError.CommitOutcomeUnknown` distinctly.
  - `BorrowedSqlRow[origin]` and `BorrowedCursorRow[origin]` expose zero-copy `StringSpan[origin]` and `Span[mut=False, UInt8, origin]` column accessors bound to the row container's lifetime.
- **0%-idle-CPU async execution**: Every async SQL operation returns a lazy `Effect[A, SqlError, R]` driven over `PendingOperation` + `ReturnWaker` + `MojoWakeSlot`.

## Optional Executable-Only AWS-LC Allocator Shim

`mpkgs/effect_sql/rust_aws_lc_allocator/` is an optional standalone `staticlib` wrapping `effect-sql/aws-lc-allocator` (`effect_sql_install_aws_lc_allocator`, returning clean `UNSUPPORTED_FEATURE` outside macOS non-FIPS targets). It is **never** linked by `libeffect_sql_bridge.a` and contains zero `#[global_allocator]` side effects in library crates.

## Feature Flags (`mpkgs/effect_sql/rust/Cargo.toml`)

- `default = ["turso"]` — core local Turso engine (`effect-sql/turso`)
- `fts` — enables Turso FTS5 indexing & `MATCH` queries (`effect-sql/fts`)
- `sync` — enables Turso sync push/pull/checkpoint/stats & `ReplicaNotAuthoritative` enforcement (`effect-sql/sync`)

## Verification Commands

```bash
# Rust bridge clippy & integration tests (default, fts, sync)
cargo clippy --offline --manifest-path mpkgs/effect_sql/rust/Cargo.toml --all-targets
cargo clippy --offline --manifest-path mpkgs/effect_sql/rust/Cargo.toml --features fts,sync --all-targets
cargo clippy --offline --manifest-path mpkgs/effect_sql/rust_aws_lc_allocator/Cargo.toml --all-targets
cargo test --offline --manifest-path mpkgs/effect_sql/rust/Cargo.toml
cargo test --offline --manifest-path mpkgs/effect_sql/rust/Cargo.toml --features fts,sync

# Mojo precompile, compile checks, compile-fail negative tests & runtime test
zig build package -j1
zig build check-sources -j1
zig build check-negative -j1
zig build build-unit-tests -j1
./zig-out/bin/test_sql_runtime
```
