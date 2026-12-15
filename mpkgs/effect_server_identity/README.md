# `mpkgs/effect_server_identity`

Mojo 1.3 + Rust C-ABI bridge for untouched `crates/effect_server_identity` (`identity.rs` workflows, unforgeable authority grants, keyring rotation, zeroized security/record memory, shared `effect_sql::SqlKernel` persistence, and `IdentityAsgiHook` over `mpkgs/asgi`).

## Architecture & Guarantees

- **Zero `#[global_allocator]`**: `mpkgs/effect_server_identity/rust/` builds as `crate-type = ["rlib", "staticlib"]` and links cleanly into unified multi-crate Rust staticlib bundles via `native_build/rust.zig`'s `rust.addBundle(...)`.
- **Zero library-chosen default memory budgets**: Consumers explicitly size `IdentityCapacity`, query exact lower bounds with `query_identity_demand(...)` (summing untouched `PreparedProviderAdmission::storage_bytes(0)`, `PreparedIdentityCrypto::storage_bytes`, `PreparedIdentityInvocations::storage_bytes`, `PreparedSecurityRecords::storage_bytes`, `PreparedRecordMemory::storage_bytes`, and `plan_layout_in_mojo`), and fund a dedicated `Region[IdentitySegment]`.
- **Password vs non-password admission isolation**: Enforces `password_workers <= max_blocking_threads`. Password hashing/verification runs on `PreparedIdentityCrypto` permits while cookie, bearer, CSRF, account, role, and ASGI authentication stages run on non-password admission so heavy password load cannot starve authenticated traffic.
- **Unforgeable grants & affine single-use semantics**:
  - Rust's `GrantTable` mints opaque non-zero grant handles (`SelfGrant`, `ProtectedRequestGrant`, affine `RecentSelfGrant`, `PendingLoginGrant`, `EnrollmentGrant`, `VerifiedExternalGrant`, `PermissionGrant`, `ScopeGrant`, `RoleGrant`, `CompletedLogin`). Mojo cannot fabricate grants from raw `user_id` bytes.
  - Sensitive workflows (`change_password`, `remove_password`, `set_email`, `set_phone_number`, MFA enrollment, passkey enrollment, `delete_account`, `request_personal_data_job`) take move-only `var grant: RecentSelfGrant` (refusing `SelfGrant` and compile-time replay in Mojo AND atomically removing the grant on use in Rust).
- **Volatile secret zeroization**:
  - Mojo's move-only, non-Copyable `SecretBytes` wipes its backing buffer in `__deinit__` through Rust `effect_identity_zeroize_bytes` (`ptr::write_volatile` + `SeqCst` fence) so `-O3` dead-store elimination cannot elide scrubbing.
  - Rust `PreparedSecurityRecords` (`SecurityBuffer`) and `PreparedRecordMemory` (`RecordBuffer`) clear backing regional slabs via `clear_zeroed()` on drop.
- **Compile-time policy & capability gates**: `IdentityHandle[Caps, Policies]` enforces bitmasks (`CAP_PASSWORD`, `CAP_ADMIN`, `CAP_EXTERNAL`, `CAP_SESSIONS`, `CAP_CONSENT`, `CAP_KEYRING`, `CAP_CONTACT`, `CAP_SNAPSHOTS`, `CAP_REQUESTS`, `POL_COOKIES`, `POL_BEARER`, `POL_PASSKEYS`, `POL_BROWSER_CSRF`, `POL_MFA`) via `comptime assert`, plus `StaticGrantPolicy[SelfLifetimeSecs, RecentLifetimeSecs]` enforcing `0 < RecentLifetimeSecs <= SelfLifetimeSecs`.
- **Store-agnostic & shared `SqlKernel` (`sqlx-turso`) modes**:
  - `--no-default-features`: store-agnostic in-memory backend (no SQL dependencies).
  - Default `sqlx-turso`: shares `mpkgs/effect_sql`'s live `SqlKernel` via `SqlxIdentityStore::from_kernel` (`open_sqlx_identity_from_client`) with `foreign_keys = ON`, zero duplicate SQL pools, and composable `identity_migration_step()` / `sqlx_migration_step()` inside ONE `_sqlx_migrations` catalog.
- **ASGI integration (`IdentityAsgiHook`)**:
  - Installs onto `AsgiExtensions` (`before_environment` runs cookie/bearer authentication; `middleware` runs CSRF + role/permission checks, returning `401`/`403` `ShortCircuit` on rejection).
  - Projects `EXT_IDENTITY_GRANT` (`read_scope_identity_grant(scope)`) with read-only claims metadata (`user_id`, `username`, `roles`, `permissions`, `authenticated`, `csrf_verified`, `has_protected_grant`) plus a request-scoped opaque `grant_id` automatically reclaimed on request drop.
  - Preserves multiple `Set-Cookie` headers across renewal, login, CSRF, and application responses.

## Build & Verification

```bash
# Rust strict clippy & tests (both store-agnostic and sqlx-turso modes)
CARGO_INCREMENTAL=0 cargo clippy --offline --manifest-path mpkgs/effect_server_identity/rust/Cargo.toml --no-default-features --all-targets -- -D warnings
CARGO_INCREMENTAL=0 cargo clippy --offline --manifest-path mpkgs/effect_server_identity/rust/Cargo.toml --all-targets -- -D warnings
CARGO_INCREMENTAL=0 cargo test --offline --manifest-path mpkgs/effect_server_identity/rust/Cargo.toml --no-default-features
CARGO_INCREMENTAL=0 cargo test --offline --manifest-path mpkgs/effect_server_identity/rust/Cargo.toml

# Mojo precompile, negative compile-fail checks, and runnable runtime + ASGI test
cd mpkgs/effect_server_identity
pixi run --manifest-path ../effect/pixi.toml zig build -j1 package check-sources check-negative build-unit-tests
./zig-out/bin/test_identity_runtime

# ReleaseFast (-O3) verification
pixi run --manifest-path ../effect/pixi.toml zig build -j1 -Doptimize=ReleaseFast build-unit-tests
./zig-out/bin/test_identity_runtime
```
